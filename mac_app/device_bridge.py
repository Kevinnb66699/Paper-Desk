import argparse
from base64 import b64encode
from contextlib import redirect_stdout
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from functools import partial
from hashlib import file_digest, sha256
from io import BytesIO
import json
import os
from pathlib import Path
import re
import signal
import sys
from tempfile import TemporaryDirectory
from time import monotonic
from unicodedata import normalize
from urllib.parse import quote_plus, urlencode

from dptrp1 import dptrp1
from requests import RequestException

from export_notes import MissingCredentials, connect_device, export_pdf, list_pdf_entries, new_device
from network_bridge import diagnose, discover_devices, network_status, scan_networks
from wifi_profiles import (
    DeviceVerificationRequired, configure_profile, connect_trusted_device, has_network_trust,
    trust_device, verify_response,
)


DEVICE_ERRORS = (dptrp1.DigitalPaperException, RequestException, KeyError, OSError, ValueError, RuntimeError)
CLOCK_ENDPOINT = "/system/configs/datetime"
TIMEZONE_ENDPOINT = "/system/configs/timezone"
SCREENSHOT_ENDPOINT = "/system/controls/screen_shot"
JPEG_SCREENSHOT_ENDPOINT = "/system/controls/screen_shot2?query=jpeg"
MAX_SCREENSHOT_BYTES = 8 * 1024 * 1024
NATIVE_NOTE_KEYWORD = "DPDocType:notebook"


def error_message(error):
    if isinstance(error, RequestException):
        return "无法访问电子纸。请确认设备已唤醒、地址正确，并和 Mac 接入同一网络。"
    if isinstance(error, KeyError):
        return "电子纸返回了无法识别的响应。请确认设备地址和配对状态。"
    return str(error)


def parse_clock(value):
    if not isinstance(value, str):
        raise ValueError("日期时间缺少时区。")
    instant = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if instant.tzinfo is None:
        raise ValueError("日期时间缺少时区。")
    return instant.astimezone(timezone.utc)


def clock_value(instant):
    return instant.isoformat(timespec="seconds").replace("+00:00", "Z")


def response_clock(response):
    header = response.headers.get("Date")
    if not header:
        return None
    # Sony appends an offset to GMT, whereas HTTP dates usually end with GMT.
    header = re.sub(r"GMT([+-]\d{2}):(\d{2})$", r"\1\2", header)
    try:
        instant = parsedate_to_datetime(header)
        if instant.tzinfo is not None:
            return clock_value(instant.astimezone(timezone.utc))
    except (ValueError, TypeError, OverflowError):
        pass
    return None


def read_clock(device):
    fields = {}
    response_time = None
    try:
        response = device._get_endpoint(TIMEZONE_ENDPOINT)
        if response.status_code == 200:
            response_time = response_clock(response)
            time_zone = response.json()["value"]
            if isinstance(time_zone, str) and time_zone:
                fields["timeZone"] = time_zone
    except (RequestException, ValueError, KeyError, TypeError):
        pass

    response = device._get_endpoint(CLOCK_ENDPOINT)
    if response.status_code in (404, 405, 501):
        if response_time is None:
            try:
                ping = device._get_endpoint("/ping")
                if ping.ok:
                    response_time = response_clock(ping)
            except RequestException:
                pass
        if response_time is not None:
            return fields | {"dateTime": response_time, "source": "header", "verified": True}
        return fields | {"verified": False, "message": "电子纸暂时未返回可读取的时间。"}
    if response.status_code != 200:
        raise ValueError(f"电子纸无法读取当前时间（HTTP {response.status_code}）。")

    try:
        instant = parse_clock(response.json()["value"])
    except (ValueError, KeyError, TypeError, OverflowError):
        return fields | {"verified": False, "message": "电子纸返回了无法识别的时间。"}
    return fields | {"dateTime": clock_value(instant), "source": "datetime", "verified": True}


def set_clock(device, target):
    target = (target or datetime.now(timezone.utc)).replace(microsecond=0)
    started = monotonic()
    try:
        response = device._put_endpoint(CLOCK_ENDPOINT, data={"value": clock_value(target)})
    except RequestException as error:
        raise ValueError("未收到电子纸的时间设置回复。请读取设备时间后再试。") from error
    if response.status_code != 204:
        raise ValueError(f"电子纸未接受时间设置（HTTP {response.status_code}）。")

    try:
        fields = read_clock(device)
    except (RequestException, ValueError):
        return {"verified": False, "message": "电子纸已接受时间设置，暂时无法读回确认。"}
    if not fields["verified"]:
        fields["message"] = "电子纸已接受时间设置。" + fields["message"]
        return fields

    seconds_since_target = (parse_clock(fields["dateTime"]) - target).total_seconds()
    if not -2 <= seconds_since_target <= monotonic() - started + 2:
        fields.update(verified=False, message="电子纸已接受时间设置，读回的时间与设置值不一致。")
    return fields


def capture_screenshot(device):
    device.session.send = partial(device.session.send, timeout=(4, 8), stream=True)
    response = device._get_endpoint(JPEG_SCREENSHOT_ENDPOINT)
    if response.status_code in (400, 404, 405, 501):
        response.close()
        response = device._get_endpoint(SCREENSHOT_ENDPOINT)

    image = bytearray()
    with response:
        if response.status_code != 200:
            raise ValueError(f"电子纸未返回截图（HTTP {response.status_code}）。")
        for block in response.iter_content(chunk_size=64 * 1024):
            if len(image) + len(block) > MAX_SCREENSHOT_BYTES:
                raise ValueError("电子纸返回的截图超过 8 MB。")
            image.extend(block)

    png = image.startswith(b"\x89PNG\r\n\x1a\n") and image.endswith(b"\x00\x00\x00\x00IEND\xaeB\x60\x82")
    jpeg = image.startswith(b"\xff\xd8\xff") and image.endswith(b"\xff\xd9")
    if not (png or jpeg):
        raise ValueError("电子纸没有返回完整的 PNG 或 JPEG 截图。")
    return b64encode(image).decode("ascii")


def export_documents(args, device, send):
    paths = json.loads(sys.stdin.readline())
    if not isinstance(paths, list) or not paths or not all(isinstance(path, str) for path in paths):
        raise ValueError("请选择要导出的 PDF。")

    output = Path(args.output).expanduser().resolve()
    failed = False
    for path in dict.fromkeys(paths):
        try:
            if not path.lower().endswith(".pdf"):
                raise ValueError("请选择电子纸上的 PDF 文件。")
            _, saved = export_pdf(device, path, output, args.overwrite)
            send("file", path=path, status="saved" if saved else "skipped")
        except DEVICE_ERRORS as error:
            send("file", path=path, status="failed", message=error_message(error))
            failed = True
    return int(failed)


def list_device_folders(device):
    return device_folder_paths(device.traverse_folder("Document"))


def device_folder_paths(entries):
    return sorted({"Document"} | {
        entry["entry_path"]
        for entry in entries
        if entry["entry_type"] == "folder" and (
            entry["entry_path"] == "Document"
            or entry["entry_path"].startswith("Document/")
        )
    })


def create_device_folder(device, parent, name):
    parent = parent.rstrip("/")
    if parent != "Document" and not parent.startswith("Document/"):
        raise ValueError("请选择电子纸 Document 目录中的文件夹。")
    if any(part in ("", ".", "..") for part in parent.split("/")):
        raise ValueError("请选择有效的上级文件夹。")
    if (not name or name in (".", "..") or "/" in name or "\\" in name
            or name != name.strip() or any(ord(character) < 32 for character in name)):
        raise ValueError("文件夹名称不能为空，也不能包含路径分隔符或首尾空格。")
    try:
        parent_info = device.list_document_info(parent)
    except dptrp1.ResolveObjectFailed as error:
        raise ValueError("所选上级文件夹在电子纸上已不存在，请刷新后重试。") from error
    if parent_info["entry_type"] != "folder":
        raise ValueError("所选上级文件夹在电子纸上已不存在，请刷新后重试。")

    path = f"{parent}/{name}"
    if device.path_exists(path):
        raise ValueError("该文件夹名称已存在，请换一个名称。")
    # The upstream new_folder helper can create missing parents and ignores HTTP failures.
    try:
        response = device._post_endpoint("/folders2", data={
            "folder_name": name, "parent_folder_id": parent_info["entry_id"]
        })
    except RequestException as error:
        raise ValueError("未收到创建结果。请刷新文件夹列表，确认是否已创建后再试。") from error
    if response.status_code != 200:
        raise ValueError(f"电子纸未接受创建请求（HTTP {response.status_code}）。请刷新文件夹列表后检查名称或权限。")
    try:
        created = device.list_document_info(path)
    except (RequestException, dptrp1.ResolveObjectFailed, KeyError, ValueError) as error:
        raise ValueError("电子纸已接受创建请求，但未能读回确认。请刷新文件夹列表后检查。") from error
    if created["entry_type"] != "folder" or created["entry_path"] != path:
        raise ValueError("电子纸已接受创建请求，但读回结果不符。请刷新文件夹列表后检查。")
    return path


def delete_device_folder(device, path):
    if (not path.startswith("Document/") or any(part in ("", ".", "..") for part in path.split("/"))
            or "\\" in path or any(ord(character) < 32 for character in path)):
        raise ValueError("请选择 Document 下的有效文件夹。")

    # The upstream resolver drops HTTP status information, and its delete helper drops the response.
    lookup = f"/resolve/entry/path/{quote_plus(path)}"
    target = device._get_endpoint(lookup)
    if target.status_code == 404:
        raise ValueError("所选文件夹已不存在，请重新读取目录。")
    if target.status_code != 200:
        raise ValueError(f"无法确认要删除的文件夹（HTTP {target.status_code}）。")
    entry = target.json()
    if not isinstance(entry, dict) or entry.get("entry_type") != "folder" or entry.get("entry_path") != path:
        raise ValueError("所选路径没有对应的电子纸文件夹。请重新读取目录。")
    folder_id = entry.get("entry_id")
    if not isinstance(folder_id, str) or folder_id == "root" or not re.fullmatch(r"[A-Za-z0-9_-]+", folder_id):
        raise ValueError("电子纸返回了无法识别的文件夹 ID。")

    try:
        response = device._delete_endpoint(f"/folders/{folder_id}", data={"force_delete_flag": "true"})
    except RequestException as error:
        raise ValueError("未收到电子纸的删除结果。请重新读取目录确认。") from error
    if response.status_code == 408:
        raise ValueError("电子纸的删除请求超时。请重新读取目录确认。")
    if not 200 <= response.status_code < 300:
        raise ValueError(f"电子纸未完成删除（HTTP {response.status_code}）。请重新读取目录。")

    try:
        readback = device._get_endpoint(lookup)
    except RequestException as error:
        raise ValueError("电子纸已接受删除，但无法读回确认。请重新读取目录。") from error
    if readback.status_code != 404:
        raise ValueError("电子纸已接受删除，但目录未确认消失。请重新读取目录。")


def validate_pdf_reference(path, document_id):
    if (not isinstance(path, str) or not path.startswith("Document/") or not path.lower().endswith(".pdf")
            or any(part in ("", ".", "..") for part in path.split("/"))):
        raise ValueError("请选择 Document 下的 PDF 文件。")
    if not isinstance(document_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", document_id) or document_id == "root":
        raise ValueError("无法识别文件 ID。请刷新文件列表。")


def resolve_selected_pdf(device, path, document_id):
    validate_pdf_reference(path, document_id)
    target = device._get_endpoint(f"/resolve/entry/path/{quote_plus(path)}")
    if target.status_code == 404:
        raise ValueError("文件已不存在或已移动。请刷新文件列表。")
    entry = verify_response(target, "核对所选文件", 200).json()
    if (not isinstance(entry, dict) or entry.get("entry_type") != "document"
            or entry.get("entry_path") != path or entry.get("entry_id") != document_id):
        raise ValueError("所选文件已变更。请刷新文件列表后重新选择。")
    return entry


def delete_device_file(device, path, document_id):
    entry = resolve_selected_pdf(device, path, document_id)
    revision = entry.get("file_revision")
    if not isinstance(revision, str) or not revision:
        raise ValueError("无法核对文件版本。请刷新文件列表。")

    try:
        response = device._delete_endpoint(f"/documents/{document_id}", data={"target_revision": revision})
    except RequestException as error:
        raise ValueError("未收到电子纸的删除结果。请刷新文件列表确认。") from error
    if response.status_code == 408:
        raise ValueError("删除请求超时。请刷新文件列表确认。")
    try:
        verify_response(response, "删除文件", 204)
    except ValueError as error:
        raise ValueError(f"{error} 请刷新文件列表后检查。") from error

    try:
        readback = device._get_endpoint(f"/resolve/entry/path/{quote_plus(path)}")
    except RequestException as error:
        raise ValueError("电子纸已接受删除，但无法读回确认。请刷新文件列表。") from error
    if readback.status_code != 404:
        raise ValueError("电子纸已接受删除，但文件路径仍未确认清空。请刷新文件列表。")


def rename_device_file(device, path, document_id, name):
    name = normalize("NFC", name.strip())
    stem = name[:-4] if name.lower().endswith(".pdf") else name
    if (stem.strip() in ("", ".", "..") or "/" in name or "\\" in name
            or any(ord(character) < 32 or ord(character) == 127 for character in name)):
        raise ValueError("请输入有效的文件名，名称不能包含路径分隔符或控制字符。")

    source = resolve_selected_pdf(device, path, document_id)
    parent, _, old_name = path.rpartition("/")
    if not name.lower().endswith(".pdf"):
        name += old_name[-4:]
    if name == old_name:
        raise ValueError("请输入与当前名称不同的文件名。")
    destination = f"{parent}/{name}"
    lookup = f"/resolve/entry/path/{quote_plus(destination)}"
    available = device._get_endpoint(lookup)
    if available.status_code == 200:
        existing = available.json()
        # A case-insensitive lookup can resolve the new spelling to this same file.
        if (not isinstance(existing, dict) or existing.get("entry_id") != document_id
                or existing.get("entry_path") != path or existing.get("entry_type") != "document"):
            raise ValueError("此文件夹已有同名文件或文件夹，请换一个名称。")
    else:
        verify_response(available, "检查新文件名", 404)

    try:
        response = device._put_endpoint(f"/documents2/{document_id}", data={"file_name": name})
    except RequestException as error:
        raise ValueError("未收到重命名结果。请刷新文件列表确认。") from error
    if response.status_code == 408:
        raise ValueError("重命名请求超时。请刷新文件列表确认。")
    verify_response(response, "重命名文件", 204)

    try:
        entry = verify_response(device._get_endpoint(lookup), "读回新文件名", 200).json()
    except (RequestException, ValueError) as error:
        raise ValueError("电子纸已接受重命名，但无法读回确认。请刷新文件列表。") from error
    if (not isinstance(entry, dict) or entry.get("entry_id") != document_id
            or entry.get("entry_path") != destination or entry.get("entry_type") != "document"
            or entry.get("document_type") != source.get("document_type")):
        raise ValueError("电子纸返回的新文件信息不符。请刷新文件列表。")
    return entry


def mark_pdf_as_note(original):
    from pypdf import PdfReader, PdfWriter
    from pypdf.errors import PyPdfError

    output = BytesIO()
    try:
        reader = PdfReader(BytesIO(original))
        if reader.is_encrypted:
            raise ValueError("受密码保护的 PDF 暂不能转换为原生笔记。")
        if any(field.get("/FT") == "/Sig" and field.get("/V") for field in (reader.get_fields() or {}).values()):
            raise ValueError("已签名的 PDF 暂不能转换为原生笔记。")
        page_count = len(reader.pages)
        if not page_count:
            raise ValueError("PDF 中没有可转换的页面。")

        writer = PdfWriter(reader, incremental=True)
        writer.add_metadata({"/Keywords": NATIVE_NOTE_KEYWORD})
        if any(obj.get_object().get("/Keywords") != NATIVE_NOTE_KEYWORD
               for obj in writer.list_objects_in_increment()):
            raise ValueError("无法仅更新 PDF 的笔记属性。")
        writer.write(output)
        marked = output.getvalue()
        check = PdfReader(BytesIO(marked))
        if (not marked.startswith(original) or len(check.pages) != page_count
                or check.metadata is None or check.metadata.get("/Keywords") != NATIVE_NOTE_KEYWORD):
            raise ValueError("PDF 增量更新校验失败。")
    except (PyPdfError, AttributeError, RecursionError, TypeError) as error:
        raise ValueError("无法读取或增量更新这份 PDF。") from error
    return marked, page_count


def convert_device_note(device, path, document_id):
    source = resolve_selected_pdf(device, path, document_id)
    if source.get("document_type") == "note":
        return source
    revision = source.get("file_revision")
    if not isinstance(revision, str) or not revision:
        raise ValueError("无法核对设备上的文件版本。请刷新文件列表。")

    endpoint = f"/documents/{document_id}/file"
    original = verify_response(device._get_endpoint(endpoint), "读取原始 PDF", 200).content
    if not original.startswith(b"%PDF-"):
        raise ValueError("电子纸返回的文件缺少 PDF 文件头。")
    marked, page_count = mark_pdf_as_note(original)
    query = urlencode({"target_revision": revision})
    filename = quote_plus(path.rsplit("/", 1)[-1])
    try:
        response = device._put_endpoint(f"{endpoint}?{query}", files={"file": (filename, marked, "rb")})
    except RequestException as error:
        raise ValueError("未收到转换结果。请刷新文件列表确认文件类型。") from error
    if response.status_code == 408:
        raise ValueError("转换请求超时。请刷新文件列表确认文件类型。")
    receipt = verify_response(response, "写入笔记属性", 200).json()
    if not isinstance(receipt, dict) or receipt.get("completed") != "yes":
        raise ValueError("电子纸尚未确认保存完整 PDF。请刷新文件列表。")

    try:
        note = resolve_selected_pdf(device, path, document_id)
        stored = verify_response(device._get_endpoint(endpoint), "读回原生笔记", 200).content
    except (RequestException, ValueError) as error:
        raise ValueError("电子纸已接收转换，读回未完成。请刷新文件列表确认文件类型。") from error
    if (note.get("document_type") != "note" or str(note.get("total_page")) != str(page_count)
            or stored != marked):
        raise ValueError("电子纸读回的类型、页数或内容未通过校验。请刷新文件列表。")
    return note


def move_device_note(device, path, parent):
    for value in (path, parent):
        parts = value.split("/")
        if parts[0] != "Document" or any(part in ("", ".", "..") for part in parts):
            raise ValueError("请选择电子纸 Document 下的笔记和目标文件夹。")
    old_parent, _, name = path.rpartition("/")
    if not old_parent or not name.lower().endswith(".pdf"):
        raise ValueError("请选择要移动的电子纸笔记。")
    if parent == old_parent:
        raise ValueError("笔记已在目标文件夹中。")

    try:
        note = device.list_document_info(path)
    except dptrp1.ResolveObjectFailed as error:
        raise ValueError("无法找到笔记或目标文件夹。请刷新设备文件后重试。") from error
    if note.get("entry_path") != path or note.get("entry_type") != "document" or note.get("document_type") != "note":
        raise ValueError("所选文件不是电子纸上的原生笔记。请刷新设备文件。")
    return move_device_pdf(device, note, parent)["entry_path"]


def move_folder_id(device, parent):
    parts = parent.split("/")
    if parts[0] != "Document" or any(part in ("", ".", "..") for part in parts):
        raise ValueError("请选择电子纸 Document 下的有效文件夹。")

    try:
        folder = device.list_document_info(parent)
    except dptrp1.ResolveObjectFailed as error:
        raise ValueError("找不到目标文件夹。请重新读取目录。") from error
    if (not isinstance(folder, dict) or folder.get("entry_type") != "folder"
            or folder.get("entry_path") not in (parent, parent + "/")):
        raise ValueError("目标文件夹已变更，请重新读取目录。")
    folder_id = folder.get("entry_id")
    if not isinstance(folder_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", folder_id):
        raise ValueError("电子纸返回了无法识别的文件或文件夹 ID。")
    return folder_id


class MoveSkipped(ValueError):
    pass


def move_device_pdf(device, source, parent, *, folder_id=None):
    old_parent, _, name = source["entry_path"].rpartition("/")
    if parent == old_parent:
        raise MoveSkipped("文件已在目标文件夹中。")
    if folder_id is None:
        folder_id = move_folder_id(device, parent)
    document_id = source.get("entry_id")
    if not isinstance(document_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", document_id):
        raise ValueError("电子纸返回了无法识别的文件或文件夹 ID。")

    destination = f"{parent}/{name}"
    lookup = f"/resolve/entry/path/{quote_plus(destination)}"
    existing = device._get_endpoint(lookup)
    conflict = "目标文件夹已有同名文件，请选择其他目录。"
    if existing.status_code == 200:
        raise MoveSkipped(conflict)
    if existing.status_code != 404:
        raise ValueError(f"无法检查目标文件名（HTTP {existing.status_code}）。")

    try:
        response = device._put_endpoint(f"/documents2/{document_id}", data={"parent_folder_id": folder_id})
    except RequestException as error:
        raise ValueError("未收到移动结果。请刷新设备文件，确认文件的位置后再试。") from error
    if response.status_code == 408:
        raise ValueError("移动请求超时。请刷新设备文件，确认文件的位置后再试。")
    if response.status_code != 204:
        try:
            code = str(response.json().get("error_code", ""))
        except (ValueError, AttributeError):
            code = ""
        if code == "40007":
            raise MoveSkipped(conflict)
        raise ValueError(f"电子纸未完成移动（HTTP {response.status_code}）。请确认目标目录和文件名。")

    try:
        moved = device.list_document_info(destination)
    except (RequestException, dptrp1.ResolveObjectFailed, KeyError, ValueError) as error:
        raise ValueError("电子纸已接受移动，但无法读回确认。请刷新设备文件。") from error
    if (not isinstance(moved, dict) or moved.get("entry_id") != document_id
            or moved.get("entry_path") != destination or moved.get("entry_type") != "document"
            or moved.get("document_type") != source.get("document_type")):
        raise ValueError("电子纸已接受移动，但读回的文件信息不符。请刷新设备文件。")
    return moved


def read_move_requests():
    try:
        requests = json.loads(sys.stdin.readline())
    except ValueError as error:
        raise ValueError("无法读取要移动的文件清单。") from error
    if not isinstance(requests, list) or not requests:
        raise ValueError("请选择要移动的 PDF 文件。")

    paths, ids = set(), set()
    for request in requests:
        if not isinstance(request, dict) or request.keys() != {"path", "documentID"}:
            raise ValueError("要移动的文件清单包含无效项。")
        path, document_id = request["path"], request["documentID"]
        validate_pdf_reference(path, document_id)
        if path in paths or document_id in ids:
            raise ValueError("要移动的文件清单包含重复项。")
        paths.add(path)
        ids.add(document_id)
    return requests


def move_device_pdfs(device, requests, parent, send):
    folder_id = move_folder_id(device, parent)
    failed = False
    for request in requests:
        path, document_id = request["path"], request["documentID"]
        try:
            source = resolve_selected_pdf(device, path, document_id)
            entry = move_device_pdf(device, source, parent, folder_id=folder_id)
        except MoveSkipped as error:
            send("move-file-result", previousPath=path, status="skipped", message=str(error))
        except DEVICE_ERRORS as error:
            send("move-file-result", previousPath=path, status="failed", message=error_message(error))
            failed = True
        else:
            send("move-file-result", previousPath=path, status="moved", message="已移到目标文件夹。",
                 **document_fields(entry))
    return int(failed)


class UploadNameConflict(ValueError):
    def __init__(self):
        super().__init__("目标文件夹已有同名项目。请选择其他文件夹或重命名本地 PDF。")


def upload_pdf(device, source, parent):
    source = Path(source)
    name = normalize("NFC", source.name)
    if source.suffix.lower() != ".pdf" or not source.is_file():
        raise ValueError("请选择 Mac 上可读取的 PDF 文件。")
    if "\\" in name or any(ord(character) < 32 for character in name):
        raise ValueError("PDF 文件名包含电子纸不支持的字符。请重命名后再上传。")
    parts = parent.split("/")
    if parts[0] != "Document" or any(part in ("", ".", "..") for part in parts):
        raise ValueError("请选择电子纸 Document 下的目标文件夹。")

    folder = verify_response(device._get_endpoint(f"/resolve/entry/path/{quote_plus(parent)}"),
                             "读取目标文件夹", 200).json()
    folder_id = folder.get("entry_id") if isinstance(folder, dict) else None
    if (not isinstance(folder, dict) or folder.get("entry_type") != "folder"
            or folder.get("entry_path") not in (parent, parent + "/")
            or not isinstance(folder_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", folder_id)):
        raise ValueError("目标文件夹已变更，请重新读取目录。")

    destination = f"{parent}/{name}"
    lookup = f"/resolve/entry/path/{quote_plus(destination)}"
    with source.open("rb") as pdf:
        if b"%PDF-" not in pdf.read(1024):
            raise ValueError("所选文件缺少 PDF 文件头。")
        pdf.seek(0)
        expected = file_digest(pdf, "sha256").digest()
        pdf.seek(0)
        existing = device._get_endpoint(lookup)
        if existing.status_code == 200:
            raise UploadNameConflict()
        verify_response(existing, "检查目标文件名", 404)

        # This endpoint rejects duplicates even if a second client creates one after our lookup.
        try:
            response = device._post_endpoint("/documents2", data={
                "file_name": name, "parent_folder_id": folder_id, "document_source": "",
            })
        except RequestException as error:
            raise ValueError("未收到电子纸的创建结果。请刷新文件列表后再试。") from error
        if response.status_code == 408:
            raise ValueError("创建文件超时。请刷新文件列表后再试。")
        if response.status_code == 400:
            try:
                detail = response.json()
            except ValueError:
                detail = None
            if isinstance(detail, dict) and str(detail.get("error_code")) == "40007":
                raise UploadNameConflict()
        created = verify_response(response, "创建 PDF", 200).json()
        document_id = created.get("document_id") if isinstance(created, dict) else None
        if not isinstance(document_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", document_id):
            raise ValueError("电子纸未返回有效的文件 ID。请刷新文件列表。")

        file_endpoint = f"/documents/{document_id}/file"
        rejected = False
        issue = None
        try:
            response = device._put_endpoint(file_endpoint, files={"file": (quote_plus(name), pdf, "rb")})
            rejected = response.status_code in (400, 403, 404, 507)
            receipt = verify_response(response, "传输 PDF", 200).json()
            if receipt.get("completed") != "yes":
                issue = "电子纸尚未确认收到完整的 PDF。"
        except RequestException:
            issue = "传输 PDF 时连接中断。"
        except (ValueError, AttributeError) as error:
            issue = str(error)
        finally:
            # Requests retains its multipart buffer in the response's prepared request.
            response = None

    try:
        entry = verify_response(device._get_endpoint(lookup), "读回 PDF 路径", 200).json()
        if (entry.get("entry_id") != document_id or entry.get("entry_path") != destination
                or entry.get("entry_type") != "document"):
            raise ValueError("电子纸返回的 PDF 路径或 ID 与上传结果不符。")
        stored = verify_response(device._get_endpoint(file_endpoint), "读回 PDF", 200).content
        if sha256(stored).digest() != expected:
            raise ValueError("读回的 PDF 内容与本地文件不一致。")
    except (RequestException, ValueError, AttributeError) as error:
        # Only roll back our own new, still-empty entry after a definite rejection.
        if rejected and discard_empty_upload(device, lookup, document_id):
            raise ValueError(f"{issue or '上传被拒绝。'} 已清理本次创建的空文件。") from error
        detail = issue or ("无法读回 PDF。" if isinstance(error, RequestException) else str(error))
        raise ValueError(f"{detail} 请刷新文件列表确认后再试。") from error
    return entry


def discard_empty_upload(device, lookup, document_id):
    try:
        response = device._get_endpoint(lookup)
        if response.status_code == 404:
            return True
        entry = verify_response(response, "读取未完成的 PDF", 200).json()
        revision = entry.get("file_revision")
        if (entry.get("entry_id") == document_id and entry.get("entry_type") == "document"
                and entry.get("file_size") in (0, "0") and isinstance(revision, str) and revision):
            response = device._delete_endpoint(f"/documents/{document_id}", data={"target_revision": revision})
            return response.status_code in (204, 404)
    except (RequestException, ValueError, AttributeError):
        pass
    return False


def upload_pdfs(device, sources, parent, send):
    failed = False
    for source in sources:
        name = Path(source).name
        try:
            entry = upload_pdf(device, source, parent)
        except UploadNameConflict as error:
            send("upload-file", name=name, status="skipped", message=str(error))
        except DEVICE_ERRORS as error:
            send("upload-file", name=name, status="failed", message=error_message(error))
            failed = True
        else:
            send("upload-file", name=name, status="uploaded", **document_fields(entry))
    return int(failed)


def document_fields(entry):
    return {"path": entry["entry_path"], "documentID": entry.get("entry_id"),
            "isNote": entry.get("document_type") == "note"}


def send_device_library(device, include_all, send):
    send("connected", address=device.addr)
    if include_all:
        entries = device.list_documents()
        send("folders", address=device.addr, folders=device_folder_paths(entries))
        documents = {entry["entry_path"]: entry for entry in entries
                     if entry["entry_type"] == "document" and entry["entry_path"].lower().endswith(".pdf")}
        for path in sorted(documents):
            send("document", **document_fields(documents[path]))
    else:
        for entry in list_pdf_entries(device, notes_only=True):
            send("document", **document_fields(entry))


def install_credentials(client_file, key_file, client_id, key):
    with TemporaryDirectory(dir=client_file.parent) as directory:
        staged_id = Path(directory) / client_file.name
        staged_key = Path(directory) / key_file.name
        staged_id.write_text(client_id)
        staged_key.write_text(key)
        staged_id.chmod(0o600)
        staged_key.chmod(0o600)
        try:
            os.link(staged_id, client_file)
            os.link(staged_key, key_file)
        except BaseException:
            for staged, installed in ((staged_id, client_file), (staged_key, key_file)):
                if installed.exists() and staged.samefile(installed):
                    installed.unlink()
            raise


def pair_device(address, send):
    client_file, key_file = map(Path, dptrp1.get_default_auth_files())
    existing_paths = map(Path, dptrp1.find_auth_files())
    if (any(path.exists() or path.is_symlink() for path in (client_file, key_file))
            or all(path.is_file() for path in existing_paths)):
        raise ValueError("Mac 上已保存配对凭据。请先使用“连接”读取这台电子纸。")

    device = new_device(address)

    def read_pin(_prompt):
        send("pin")
        pin = sys.stdin.readline().strip()
        if not pin.isascii() or not pin.isdigit():
            raise ValueError("请输入电子纸显示的数字 PIN。")
        return pin

    def check_response(response, **_kwargs):
        if response.url.endswith("/register/cleanup") and not response.ok:
            raise ValueError("无法清理电子纸的配对会话。请唤醒电子纸后再试。")
        response.raise_for_status()

    device.session.hooks["response"].append(check_response)

    # Upstream prompts via the input name in its module. Keep the PIN off the command line.
    dptrp1.input = read_pin
    try:
        credentials = device.register()
    except (RequestException, KeyError) as error:
        raise ValueError("电子纸配对失败。请检查连接并使用屏幕上新显示的 PIN 重试。") from error
    finally:
        del dptrp1.input

    if not credentials:
        raise ValueError("电子纸配对失败。请使用屏幕上新显示的 PIN 重试。")
    _, key, client_id = credentials
    device.authenticate(client_id, key.encode())
    try:
        install_credentials(client_file, key_file, client_id, key)
    except FileExistsError as error:
        raise ValueError("配对期间发现另一份配对凭据。请使用“连接”验证现有配对。") from error


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    listing = commands.add_parser("list")
    listing.add_argument("--addr")
    listing.add_argument("--all", action="store_true")
    commands.add_parser("folders").add_argument("--addr")
    folder_create = commands.add_parser("create-folder")
    folder_create.add_argument("--addr")
    folder_create.add_argument("--parent", required=True)
    folder_create.add_argument("--name", required=True)
    folder_delete = commands.add_parser("delete-folder")
    folder_delete.add_argument("--addr", required=True)
    folder_delete.add_argument("--path", required=True)
    file_delete = commands.add_parser("delete-file")
    file_delete.add_argument("--addr", required=True)
    file_delete.add_argument("--path", required=True)
    file_delete.add_argument("--id", required=True)
    file_rename = commands.add_parser("rename-file")
    file_rename.add_argument("--addr", required=True)
    file_rename.add_argument("--path", required=True)
    file_rename.add_argument("--id", required=True)
    file_rename.add_argument("--name", required=True)
    convert = commands.add_parser("convert-note")
    convert.add_argument("--addr", required=True)
    convert.add_argument("--path", required=True)
    convert.add_argument("--id", required=True)
    move = commands.add_parser("move-note")
    move.add_argument("--addr", required=True)
    move.add_argument("--path", required=True)
    move.add_argument("--parent", required=True)
    move_file = commands.add_parser("move-file")
    move_file.add_argument("--addr", required=True)
    move_file.add_argument("--path", required=True)
    move_file.add_argument("--id", required=True)
    move_file.add_argument("--parent", required=True)
    move_files = commands.add_parser("move-files")
    move_files.add_argument("--addr", required=True)
    move_files.add_argument("--parent", required=True)
    upload = commands.add_parser("upload")
    upload.add_argument("--addr", required=True)
    upload.add_argument("--file", help="单个 PDF 的路径，省略时从标准输入读取路径数组")
    upload.add_argument("--parent", required=True)
    export = commands.add_parser("export")
    export.add_argument("--addr")
    export.add_argument("--output", required=True)
    export.add_argument("--overwrite", action="store_true")
    pair = commands.add_parser("pair")
    pair.add_argument("--addr", required=True)
    commands.add_parser("screenshot").add_argument("--addr", required=True)
    commands.add_parser("clock").add_argument("--addr")
    clock_set = commands.add_parser("set-clock")
    clock_set.add_argument("--addr")
    clock_set.add_argument("--at")
    for command in ("discover", "diagnose", "network", "scan", "trust", "wifi-profile"):
        commands.add_parser(command).add_argument(
            "--addr", required=command in ("diagnose", "trust", "wifi-profile")
        )
    args = parser.parse_args()
    protocol = sys.stdout

    def send(event_type, **fields):
        print(json.dumps({"type": event_type, **fields}, ensure_ascii=False), file=protocol, flush=True)

    result = 0
    try:
        with open(os.devnull, "w") as logs, redirect_stdout(logs):
            if args.command == "pair":
                pair_device(args.addr, send)
            elif args.command == "discover":
                discover_devices(send)
            elif args.command == "diagnose":
                diagnose(args.addr, send)
            elif args.command == "trust":
                trust_device(args.addr, send)
            elif args.command == "wifi-profile":
                configure_profile(args.addr, json.loads(sys.stdin.readline()))
            elif args.command == "screenshot":
                device = connect_trusted_device(args.addr, reuse_device_identity=True)
                with device.session:
                    image = capture_screenshot(device)
                send("screenshot", image=image)
            elif args.command in ("network", "scan"):
                trusted = has_network_trust(args.addr)
                device = (connect_trusted_device(args.addr) if trusted
                          else connect_device(args.addr, timeout=(4, 8)))
                with device.session:
                    if args.command == "network":
                        network_status(device, lambda event, **fields: send(event, trusted=trusted, **fields))
                    else:
                        scan_networks(device, send)
            elif args.command == "clock":
                send("clock", **read_clock(connect_device(args.addr, timeout=(4, 8))))
            elif args.command == "set-clock":
                try:
                    target = parse_clock(args.at) if args.at is not None else None
                except (ValueError, OverflowError) as error:
                    raise ValueError("请输入有效的日期和时间。") from error
                send("clock", **set_clock(connect_device(args.addr, timeout=(4, 8)), target))
            elif args.command == "folders":
                device = connect_device(args.addr)
                send("folders", address=device.addr, folders=list_device_folders(device))
            elif args.command == "create-folder":
                device = connect_device(args.addr)
                path = create_device_folder(device, args.parent, args.name)
                send("folder-created", path=path)
            elif args.command == "delete-folder":
                device = connect_device(args.addr)
                delete_device_folder(device, args.path)
                send("folder-deleted", path=args.path)
            elif args.command == "delete-file":
                device = connect_device(args.addr)
                with device.session:
                    delete_device_file(device, args.path, args.id)
                send("file-deleted", path=args.path)
            elif args.command == "rename-file":
                device = connect_device(args.addr)
                with device.session:
                    entry = rename_device_file(device, args.path, args.id, args.name)
                send("file-renamed", previousPath=args.path, **document_fields(entry))
            elif args.command == "convert-note":
                device = connect_trusted_device(args.addr, reuse_device_identity=True)
                with device.session:
                    entry = convert_device_note(device, args.path, args.id)
                send("note-converted", **document_fields(entry))
            elif args.command == "move-note":
                device = connect_device(args.addr)
                path = move_device_note(device, args.path, args.parent)
                send("note-moved", path=path, previousPath=args.path)
            elif args.command == "move-file":
                device = connect_device(args.addr)
                with device.session:
                    source = resolve_selected_pdf(device, args.path, args.id)
                    entry = move_device_pdf(device, source, args.parent)
                send("file-moved", previousPath=args.path, **document_fields(entry))
            elif args.command == "move-files":
                requests = read_move_requests()
                device = connect_device(args.addr)
                with device.session:
                    result = move_device_pdfs(device, requests, args.parent, send)
            elif args.command == "upload":
                sources = [args.file] if args.file is not None else json.loads(sys.stdin.readline())
                if not isinstance(sources, list) or not sources or not all(isinstance(path, str) and path for path in sources):
                    raise ValueError("请选择至少一份要上传的 PDF。")
                device = connect_trusted_device(args.addr, reuse_device_identity=True)
                with device.session:
                    if args.file is None:
                        result = upload_pdfs(device, sources, args.parent, send)
                    else:
                        entry = upload_pdf(device, args.file, args.parent)
                        send("pdf-uploaded", **document_fields(entry))
            else:
                device = connect_device(args.addr)
                if args.command == "list":
                    send_device_library(device, args.all, send)
                else:
                    result = export_documents(args, device, send)
    except MissingCredentials:
        send("error", code="pairingRequired", message="找不到这台 Mac 的配对凭据。请填写设备 IP 并进行配对。")
        return 1
    except DeviceVerificationRequired as error:
        send("error", code="deviceVerificationRequired", message=str(error))
        return 1
    except DEVICE_ERRORS as error:
        send("error", message=error_message(error))
        return 1

    send("done")
    return result


def stop(_signal, _frame):
    raise SystemExit(130)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, stop)
    raise SystemExit(main())
