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

from export_notes import MissingCredentials, connect_device, export_pdf, list_pdf_entries, new_device, tr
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
        return tr(
            "无法访问电子纸。请确认设备已唤醒、地址正确，并和 Mac 接入同一网络。",
            "The Digital Paper is unreachable. Wake the device, check its address, and make sure it shares a network with your Mac.",
        )
    if isinstance(error, KeyError):
        return tr(
            "电子纸返回了无法识别的响应。请确认设备地址和配对状态。",
            "The Digital Paper returned an unrecognized response. Check the device address and pairing status.",
        )
    return str(error)


def parse_clock(value):
    if not isinstance(value, str):
        raise ValueError(tr("日期时间缺少时区。", "The date and time have no time zone."))
    instant = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if instant.tzinfo is None:
        raise ValueError(tr("日期时间缺少时区。", "The date and time have no time zone."))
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
        return fields | {"verified": False, "message": tr(
            "电子纸暂时未返回可读取的时间。",
            "The Digital Paper did not return a readable time.",
        )}
    if response.status_code != 200:
        raise ValueError(tr(
            f"电子纸无法读取当前时间（HTTP {response.status_code}）。",
            f"Could not read the current time from the Digital Paper (HTTP {response.status_code}).",
        ))

    try:
        instant = parse_clock(response.json()["value"])
    except (ValueError, KeyError, TypeError, OverflowError):
        return fields | {"verified": False, "message": tr(
            "电子纸返回了无法识别的时间。",
            "The Digital Paper returned an unrecognized time.",
        )}
    return fields | {"dateTime": clock_value(instant), "source": "datetime", "verified": True}


def set_clock(device, target):
    target = (target or datetime.now(timezone.utc)).replace(microsecond=0)
    started = monotonic()
    try:
        response = device._put_endpoint(CLOCK_ENDPOINT, data={"value": clock_value(target)})
    except RequestException as error:
        raise ValueError(tr(
            "未收到电子纸的时间设置回复。请读取设备时间后再试。",
            "The Digital Paper did not respond to the time update. Read the device time before trying again.",
        )) from error
    if response.status_code != 204:
        raise ValueError(tr(
            f"电子纸未接受时间设置（HTTP {response.status_code}）。",
            f"The Digital Paper rejected the time update (HTTP {response.status_code}).",
        ))

    try:
        fields = read_clock(device)
    except (RequestException, ValueError):
        return {"verified": False, "message": tr(
            "电子纸已接受时间设置，暂时无法读回确认。",
            "The Digital Paper accepted the time update. The new time could not be verified.",
        )}
    if not fields["verified"]:
        fields["message"] = tr("电子纸已接受时间设置。", "The Digital Paper accepted the time update. ") + fields["message"]
        return fields

    seconds_since_target = (parse_clock(fields["dateTime"]) - target).total_seconds()
    if not -2 <= seconds_since_target <= monotonic() - started + 2:
        fields.update(verified=False, message=tr(
            "电子纸已接受时间设置，读回的时间与设置值不一致。",
            "The Digital Paper accepted the time update. The reported time differs from the time requested.",
        ))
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
            raise ValueError(tr(
                f"电子纸未返回截图（HTTP {response.status_code}）。",
                f"The Digital Paper did not return a screenshot (HTTP {response.status_code}).",
            ))
        for block in response.iter_content(chunk_size=64 * 1024):
            if len(image) + len(block) > MAX_SCREENSHOT_BYTES:
                raise ValueError(tr("电子纸返回的截图超过 8 MB。", "The screenshot from the Digital Paper exceeds 8 MB."))
            image.extend(block)

    png = image.startswith(b"\x89PNG\r\n\x1a\n") and image.endswith(b"\x00\x00\x00\x00IEND\xaeB\x60\x82")
    jpeg = image.startswith(b"\xff\xd8\xff") and image.endswith(b"\xff\xd9")
    if not (png or jpeg):
        raise ValueError(tr(
            "电子纸没有返回完整的 PNG 或 JPEG 截图。",
            "The Digital Paper did not return a complete PNG or JPEG screenshot.",
        ))
    return b64encode(image).decode("ascii")


def export_documents(args, device, send):
    paths = json.loads(sys.stdin.readline())
    if not isinstance(paths, list) or not paths or not all(isinstance(path, str) for path in paths):
        raise ValueError(tr("请选择要导出的 PDF。", "Select a PDF to export."))

    output = Path(args.output).expanduser().resolve()
    failed = False
    for path in dict.fromkeys(paths):
        try:
            if not path.lower().endswith(".pdf"):
                raise ValueError(tr("请选择电子纸上的 PDF 文件。", "Select a PDF on the Digital Paper."))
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
        raise ValueError(tr("请选择电子纸 Document 目录中的文件夹。", "Select a folder in the Digital Paper's Document directory."))
    if any(part in ("", ".", "..") for part in parent.split("/")):
        raise ValueError(tr("请选择有效的上级文件夹。", "Select a valid parent folder."))
    if (not name or name in (".", "..") or "/" in name or "\\" in name
            or name != name.strip() or any(ord(character) < 32 for character in name)):
        raise ValueError(tr(
            "文件夹名称不能为空，也不能包含路径分隔符或首尾空格。",
            "Enter a folder name without path separators or leading or trailing spaces.",
        ))
    try:
        parent_info = device.list_document_info(parent)
    except dptrp1.ResolveObjectFailed as error:
        raise ValueError(tr(
            "所选上级文件夹在电子纸上已不存在，请刷新后重试。",
            "The selected parent folder no longer exists on the Digital Paper. Refresh and try again.",
        )) from error
    if parent_info["entry_type"] != "folder":
        raise ValueError(tr(
            "所选上级文件夹在电子纸上已不存在，请刷新后重试。",
            "The selected parent folder no longer exists on the Digital Paper. Refresh and try again.",
        ))

    path = f"{parent}/{name}"
    if device.path_exists(path):
        raise ValueError(tr("该文件夹名称已存在，请换一个名称。", "A folder with that name already exists. Choose a different name."))
    # The upstream new_folder helper can create missing parents and ignores HTTP failures.
    try:
        response = device._post_endpoint("/folders2", data={
            "folder_name": name, "parent_folder_id": parent_info["entry_id"]
        })
    except RequestException as error:
        raise ValueError(tr(
            "未收到创建结果。请刷新文件夹列表，确认是否已创建后再试。",
            "No response was received for folder creation. Refresh the folder list to check whether the folder was created before trying again.",
        )) from error
    if response.status_code != 200:
        raise ValueError(tr(
            f"电子纸未接受创建请求（HTTP {response.status_code}）。请刷新文件夹列表后检查名称或权限。",
            f"The Digital Paper rejected the request to create the folder (HTTP {response.status_code}). Refresh the folder list and check the name or permissions.",
        ))
    try:
        created = device.list_document_info(path)
    except (RequestException, dptrp1.ResolveObjectFailed, KeyError, ValueError) as error:
        raise ValueError(tr(
            "电子纸已接受创建请求，但未能读回确认。请刷新文件夹列表后检查。",
            "The Digital Paper accepted the request to create the folder. Refresh the folder list to verify the result.",
        )) from error
    if created["entry_type"] != "folder" or created["entry_path"] != path:
        raise ValueError(tr(
            "电子纸已接受创建请求，但读回结果不符。请刷新文件夹列表后检查。",
            "The Digital Paper accepted the request to create the folder. The returned folder information did not match. Refresh the folder list and check again.",
        ))
    return path


def delete_device_folder(device, path):
    if (not path.startswith("Document/") or any(part in ("", ".", "..") for part in path.split("/"))
            or "\\" in path or any(ord(character) < 32 for character in path)):
        raise ValueError(tr("请选择 Document 下的有效文件夹。", "Select a valid folder under Document."))

    # The upstream resolver drops HTTP status information, and its delete helper drops the response.
    lookup = f"/resolve/entry/path/{quote_plus(path)}"
    target = device._get_endpoint(lookup)
    if target.status_code == 404:
        raise ValueError(tr("所选文件夹已不存在，请重新读取目录。", "The selected folder no longer exists. Reload the directory."))
    if target.status_code != 200:
        raise ValueError(tr(
            f"无法确认要删除的文件夹（HTTP {target.status_code}）。",
            f"Could not verify the folder to delete (HTTP {target.status_code}).",
        ))
    entry = target.json()
    if not isinstance(entry, dict) or entry.get("entry_type") != "folder" or entry.get("entry_path") != path:
        raise ValueError(tr(
            "所选路径没有对应的电子纸文件夹。请重新读取目录。",
            "The selected path does not correspond to a folder on the Digital Paper. Reload the directory.",
        ))
    folder_id = entry.get("entry_id")
    if not isinstance(folder_id, str) or folder_id == "root" or not re.fullmatch(r"[A-Za-z0-9_-]+", folder_id):
        raise ValueError(tr("电子纸返回了无法识别的文件夹 ID。", "The Digital Paper returned an unrecognized folder ID."))

    try:
        response = device._delete_endpoint(f"/folders/{folder_id}", data={"force_delete_flag": "true"})
    except RequestException as error:
        raise ValueError(tr(
            "未收到电子纸的删除结果。请重新读取目录确认。",
            "The Digital Paper did not report the result of the deletion. Reload the directory to check.",
        )) from error
    if response.status_code == 408:
        raise ValueError(tr(
            "电子纸的删除请求超时。请重新读取目录确认。",
            "The deletion request timed out. Reload the directory to check.",
        ))
    if not 200 <= response.status_code < 300:
        raise ValueError(tr(
            f"电子纸未完成删除（HTTP {response.status_code}）。请重新读取目录。",
            f"The Digital Paper did not complete the deletion (HTTP {response.status_code}). Reload the directory.",
        ))

    try:
        readback = device._get_endpoint(lookup)
    except RequestException as error:
        raise ValueError(tr(
            "电子纸已接受删除，但无法读回确认。请重新读取目录。",
            "The Digital Paper accepted the deletion. Reload the directory to verify the result.",
        )) from error
    if readback.status_code != 404:
        raise ValueError(tr(
            "电子纸已接受删除，但目录未确认消失。请重新读取目录。",
            "The Digital Paper accepted the deletion. Reload the directory to confirm that the folder is gone.",
        ))


def validate_pdf_reference(path, document_id):
    if (not isinstance(path, str) or not path.startswith("Document/") or not path.lower().endswith(".pdf")
            or any(part in ("", ".", "..") for part in path.split("/"))):
        raise ValueError(tr("请选择 Document 下的 PDF 文件。", "Select a PDF under Document."))
    if not isinstance(document_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", document_id) or document_id == "root":
        raise ValueError(tr("无法识别文件 ID。请刷新文件列表。", "The file ID is unrecognized. Refresh the file list."))


def resolve_selected_pdf(device, path, document_id):
    validate_pdf_reference(path, document_id)
    target = device._get_endpoint(f"/resolve/entry/path/{quote_plus(path)}")
    if target.status_code == 404:
        raise ValueError(tr("文件已不存在或已移动。请刷新文件列表。", "The file was removed or moved. Refresh the file list."))
    entry = verify_response(target, tr("核对所选文件", "verify the selected file"), 200).json()
    if (not isinstance(entry, dict) or entry.get("entry_type") != "document"
            or entry.get("entry_path") != path or entry.get("entry_id") != document_id):
        raise ValueError(tr(
            "所选文件已变更。请刷新文件列表后重新选择。",
            "The selected file has changed. Refresh the file list and select it again.",
        ))
    return entry


def delete_device_file(device, path, document_id):
    entry = resolve_selected_pdf(device, path, document_id)
    revision = entry.get("file_revision")
    if not isinstance(revision, str) or not revision:
        raise ValueError(tr("无法核对文件版本。请刷新文件列表。", "Could not verify the file version. Refresh the file list."))

    try:
        response = device._delete_endpoint(f"/documents/{document_id}", data={"target_revision": revision})
    except RequestException as error:
        raise ValueError(tr(
            "未收到电子纸的删除结果。请刷新文件列表确认。",
            "The Digital Paper did not report the result of the deletion. Refresh the file list to check.",
        )) from error
    if response.status_code == 408:
        raise ValueError(tr("删除请求超时。请刷新文件列表确认。", "The deletion request timed out. Refresh the file list to check."))
    try:
        verify_response(response, tr("删除文件", "delete the file"), 204)
    except ValueError as error:
        raise ValueError(tr(f"{error} 请刷新文件列表后检查。", f"{error} Refresh the file list and check again.")) from error

    try:
        readback = device._get_endpoint(f"/resolve/entry/path/{quote_plus(path)}")
    except RequestException as error:
        raise ValueError(tr(
            "电子纸已接受删除，但无法读回确认。请刷新文件列表。",
            "The Digital Paper accepted the deletion. Refresh the file list to verify the result.",
        )) from error
    if readback.status_code != 404:
        raise ValueError(tr(
            "电子纸已接受删除，但文件路径仍未确认清空。请刷新文件列表。",
            "The Digital Paper accepted the deletion. Refresh the file list to confirm that the path is clear.",
        ))


def rename_device_file(device, path, document_id, name):
    name = normalize("NFC", name.strip())
    stem = name[:-4] if name.lower().endswith(".pdf") else name
    if (stem.strip() in ("", ".", "..") or "/" in name or "\\" in name
            or any(ord(character) < 32 or ord(character) == 127 for character in name)):
        raise ValueError(tr(
            "请输入有效的文件名，名称不能包含路径分隔符或控制字符。",
            "Enter a valid filename without path separators or control characters.",
        ))

    source = resolve_selected_pdf(device, path, document_id)
    parent, _, old_name = path.rpartition("/")
    if not name.lower().endswith(".pdf"):
        name += old_name[-4:]
    if name == old_name:
        raise ValueError(tr("请输入与当前名称不同的文件名。", "Enter a filename different from the current one."))
    destination = f"{parent}/{name}"
    lookup = f"/resolve/entry/path/{quote_plus(destination)}"
    available = device._get_endpoint(lookup)
    if available.status_code == 200:
        existing = available.json()
        # A case-insensitive lookup can resolve the new spelling to this same file.
        if (not isinstance(existing, dict) or existing.get("entry_id") != document_id
                or existing.get("entry_path") != path or existing.get("entry_type") != "document"):
            raise ValueError(tr(
                "此文件夹已有同名文件或文件夹，请换一个名称。",
                "This folder already contains a file or folder with that name. Choose a different name.",
            ))
    else:
        verify_response(available, tr("检查新文件名", "check the new filename"), 404)

    try:
        response = device._put_endpoint(f"/documents2/{document_id}", data={"file_name": name})
    except RequestException as error:
        raise ValueError(tr(
            "未收到重命名结果。请刷新文件列表确认。",
            "No response was received for the rename. Refresh the file list to check.",
        )) from error
    if response.status_code == 408:
        raise ValueError(tr("重命名请求超时。请刷新文件列表确认。", "The rename request timed out. Refresh the file list to check."))
    verify_response(response, tr("重命名文件", "rename the file"), 204)

    try:
        entry = verify_response(device._get_endpoint(lookup), tr("读回新文件名", "read back the new filename"), 200).json()
    except (RequestException, ValueError) as error:
        raise ValueError(tr(
            "电子纸已接受重命名，但无法读回确认。请刷新文件列表。",
            "The Digital Paper accepted the rename. Refresh the file list to verify the result.",
        )) from error
    if (not isinstance(entry, dict) or entry.get("entry_id") != document_id
            or entry.get("entry_path") != destination or entry.get("entry_type") != "document"
            or entry.get("document_type") != source.get("document_type")):
        raise ValueError(tr(
            "电子纸返回的新文件信息不符。请刷新文件列表。",
            "The Digital Paper returned unexpected information about the renamed file. Refresh the file list.",
        ))
    return entry


def mark_pdf_as_note(original):
    from pypdf import PdfReader, PdfWriter
    from pypdf.errors import PyPdfError

    output = BytesIO()
    try:
        reader = PdfReader(BytesIO(original))
        if reader.is_encrypted:
            raise ValueError(tr(
                "受密码保护的 PDF 暂不能转换为原生笔记。",
                "Password-protected PDFs cannot be converted to native notes.",
            ))
        if any(field.get("/FT") == "/Sig" and field.get("/V") for field in (reader.get_fields() or {}).values()):
            raise ValueError(tr("已签名的 PDF 暂不能转换为原生笔记。", "Signed PDFs cannot be converted to native notes."))
        page_count = len(reader.pages)
        if not page_count:
            raise ValueError(tr("PDF 中没有可转换的页面。", "The PDF has no pages to convert."))

        writer = PdfWriter(reader, incremental=True)
        writer.add_metadata({"/Keywords": NATIVE_NOTE_KEYWORD})
        if any(obj.get_object().get("/Keywords") != NATIVE_NOTE_KEYWORD
               for obj in writer.list_objects_in_increment()):
            raise ValueError(tr("无法仅更新 PDF 的笔记属性。", "Could not update the PDF's note properties alone."))
        writer.write(output)
        marked = output.getvalue()
        check = PdfReader(BytesIO(marked))
        if (not marked.startswith(original) or len(check.pages) != page_count
                or check.metadata is None or check.metadata.get("/Keywords") != NATIVE_NOTE_KEYWORD):
            raise ValueError(tr("PDF 增量更新校验失败。", "The PDF incremental update failed verification."))
    except (PyPdfError, AttributeError, RecursionError, TypeError) as error:
        raise ValueError(tr("无法读取或增量更新这份 PDF。", "Could not read or incrementally update this PDF.")) from error
    return marked, page_count


def convert_device_note(device, path, document_id):
    source = resolve_selected_pdf(device, path, document_id)
    if source.get("document_type") == "note":
        return source
    revision = source.get("file_revision")
    if not isinstance(revision, str) or not revision:
        raise ValueError(tr(
            "无法核对设备上的文件版本。请刷新文件列表。",
            "Could not verify the file version on the Digital Paper. Refresh the file list.",
        ))

    endpoint = f"/documents/{document_id}/file"
    original = verify_response(device._get_endpoint(endpoint), tr("读取原始 PDF", "read the original PDF"), 200).content
    if not original.startswith(b"%PDF-"):
        raise ValueError(tr("电子纸返回的文件缺少 PDF 文件头。", "The file returned by the Digital Paper has no PDF header."))
    marked, page_count = mark_pdf_as_note(original)
    query = urlencode({"target_revision": revision})
    filename = quote_plus(path.rsplit("/", 1)[-1])
    try:
        response = device._put_endpoint(f"{endpoint}?{query}", files={"file": (filename, marked, "rb")})
    except RequestException as error:
        raise ValueError(tr(
            "未收到转换结果。请刷新文件列表确认文件类型。",
            "No response was received for the conversion. Refresh the file list to check the file type.",
        )) from error
    if response.status_code == 408:
        raise ValueError(tr(
            "转换请求超时。请刷新文件列表确认文件类型。",
            "The conversion request timed out. Refresh the file list to check the file type.",
        ))
    receipt = verify_response(response, tr("写入笔记属性", "write the note properties"), 200).json()
    if not isinstance(receipt, dict) or receipt.get("completed") != "yes":
        raise ValueError(tr(
            "电子纸尚未确认保存完整 PDF。请刷新文件列表。",
            "The Digital Paper has yet to confirm that it saved the complete PDF. Refresh the file list.",
        ))

    try:
        note = resolve_selected_pdf(device, path, document_id)
        stored = verify_response(device._get_endpoint(endpoint), tr("读回原生笔记", "read back the native note"), 200).content
    except (RequestException, ValueError) as error:
        raise ValueError(tr(
            "电子纸已接收转换，读回未完成。请刷新文件列表确认文件类型。",
            "The Digital Paper accepted the conversion. The readback was incomplete. Refresh the file list to check the file type.",
        )) from error
    if (note.get("document_type") != "note" or str(note.get("total_page")) != str(page_count)
            or stored != marked):
        raise ValueError(tr(
            "电子纸读回的类型、页数或内容未通过校验。请刷新文件列表。",
            "The file type, page count, or content returned by the Digital Paper failed verification. Refresh the file list.",
        ))
    return note


def move_device_note(device, path, parent):
    for value in (path, parent):
        parts = value.split("/")
        if parts[0] != "Document" or any(part in ("", ".", "..") for part in parts):
            raise ValueError(tr(
                "请选择电子纸 Document 下的笔记和目标文件夹。",
                "Select a note and a destination folder under Document on the Digital Paper.",
            ))
    old_parent, _, name = path.rpartition("/")
    if not old_parent or not name.lower().endswith(".pdf"):
        raise ValueError(tr("请选择要移动的电子纸笔记。", "Select a Digital Paper note to move."))
    if parent == old_parent:
        raise ValueError(tr("笔记已在目标文件夹中。", "The note is already in the destination folder."))

    try:
        note = device.list_document_info(path)
    except dptrp1.ResolveObjectFailed as error:
        raise ValueError(tr(
            "无法找到笔记或目标文件夹。请刷新设备文件后重试。",
            "Could not find the note or destination folder. Refresh the device file list and try again.",
        )) from error
    if note.get("entry_path") != path or note.get("entry_type") != "document" or note.get("document_type") != "note":
        raise ValueError(tr(
            "所选文件不是电子纸上的原生笔记。请刷新设备文件。",
            "The selected file is not a native note on the Digital Paper. Refresh the device file list.",
        ))
    return move_device_pdf(device, note, parent)["entry_path"]


def move_folder_id(device, parent):
    parts = parent.split("/")
    if parts[0] != "Document" or any(part in ("", ".", "..") for part in parts):
        raise ValueError(tr("请选择电子纸 Document 下的有效文件夹。", "Select a valid folder under Document on the Digital Paper."))

    try:
        folder = device.list_document_info(parent)
    except dptrp1.ResolveObjectFailed as error:
        raise ValueError(tr(
            "找不到目标文件夹。请重新读取目录。",
            "The destination folder could not be found. Reload the directory.",
        )) from error
    if (not isinstance(folder, dict) or folder.get("entry_type") != "folder"
            or folder.get("entry_path") not in (parent, parent + "/")):
        raise ValueError(tr("目标文件夹已变更，请重新读取目录。", "The destination folder has changed. Reload the directory."))
    folder_id = folder.get("entry_id")
    if not isinstance(folder_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", folder_id):
        raise ValueError(tr("电子纸返回了无法识别的文件或文件夹 ID。", "The Digital Paper returned an unrecognized file or folder ID."))
    return folder_id


class MoveSkipped(ValueError):
    pass


def move_device_pdf(device, source, parent, *, folder_id=None):
    old_parent, _, name = source["entry_path"].rpartition("/")
    if parent == old_parent:
        raise MoveSkipped(tr("文件已在目标文件夹中。", "The file is already in the destination folder."))
    if folder_id is None:
        folder_id = move_folder_id(device, parent)
    document_id = source.get("entry_id")
    if not isinstance(document_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", document_id):
        raise ValueError(tr("电子纸返回了无法识别的文件或文件夹 ID。", "The Digital Paper returned an unrecognized file or folder ID."))

    destination = f"{parent}/{name}"
    lookup = f"/resolve/entry/path/{quote_plus(destination)}"
    existing = device._get_endpoint(lookup)
    conflict = tr(
        "目标文件夹已有同名文件，请选择其他目录。",
        "The destination folder already contains a file with that name. Choose a different folder.",
    )
    if existing.status_code == 200:
        raise MoveSkipped(conflict)
    if existing.status_code != 404:
        raise ValueError(tr(
            f"无法检查目标文件名（HTTP {existing.status_code}）。",
            f"Could not check the destination filename (HTTP {existing.status_code}).",
        ))

    try:
        response = device._put_endpoint(f"/documents2/{document_id}", data={"parent_folder_id": folder_id})
    except RequestException as error:
        raise ValueError(tr(
            "未收到移动结果。请刷新设备文件，确认文件的位置后再试。",
            "No response was received for the move. Refresh the device file list and check the file's location before trying again.",
        )) from error
    if response.status_code == 408:
        raise ValueError(tr(
            "移动请求超时。请刷新设备文件，确认文件的位置后再试。",
            "The move request timed out. Refresh the device file list and check the file's location before trying again.",
        ))
    if response.status_code != 204:
        try:
            code = str(response.json().get("error_code", ""))
        except (ValueError, AttributeError):
            code = ""
        if code == "40007":
            raise MoveSkipped(conflict)
        raise ValueError(tr(
            f"电子纸未完成移动（HTTP {response.status_code}）。请确认目标目录和文件名。",
            f"The Digital Paper did not complete the move (HTTP {response.status_code}). Check the destination folder and filename.",
        ))

    try:
        moved = device.list_document_info(destination)
    except (RequestException, dptrp1.ResolveObjectFailed, KeyError, ValueError) as error:
        raise ValueError(tr(
            "电子纸已接受移动，但无法读回确认。请刷新设备文件。",
            "The Digital Paper accepted the move. Refresh the device file list to verify the result.",
        )) from error
    if (not isinstance(moved, dict) or moved.get("entry_id") != document_id
            or moved.get("entry_path") != destination or moved.get("entry_type") != "document"
            or moved.get("document_type") != source.get("document_type")):
        raise ValueError(tr(
            "电子纸已接受移动，但读回的文件信息不符。请刷新设备文件。",
            "The Digital Paper accepted the move. The file information it returned did not match. Refresh the device file list.",
        ))
    return moved


def read_move_requests():
    try:
        requests = json.loads(sys.stdin.readline())
    except ValueError as error:
        raise ValueError(tr("无法读取要移动的文件清单。", "Could not read the list of files to move.")) from error
    if not isinstance(requests, list) or not requests:
        raise ValueError(tr("请选择要移动的 PDF 文件。", "Select the PDFs to move."))

    paths, ids = set(), set()
    for request in requests:
        if not isinstance(request, dict) or request.keys() != {"path", "documentID"}:
            raise ValueError(tr("要移动的文件清单包含无效项。", "The list of files to move contains an invalid entry."))
        path, document_id = request["path"], request["documentID"]
        validate_pdf_reference(path, document_id)
        if path in paths or document_id in ids:
            raise ValueError(tr("要移动的文件清单包含重复项。", "The list of files to move contains a duplicate entry."))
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
            send("move-file-result", previousPath=path, status="moved", message=tr(
                "已移到目标文件夹。",
                "Moved to the destination folder.",
            ),
                 **document_fields(entry))
    return int(failed)


class UploadNameConflict(ValueError):
    def __init__(self):
        super().__init__(tr(
            "目标文件夹已有同名项目。请选择其他文件夹或重命名本地 PDF。",
            "The destination folder already contains an item with that name. Choose another folder or rename the local PDF.",
        ))


def upload_pdf(device, source, parent):
    source = Path(source)
    name = normalize("NFC", source.name)
    if source.suffix.lower() != ".pdf" or not source.is_file():
        raise ValueError(tr("请选择 Mac 上可读取的 PDF 文件。", "Select a readable PDF on your Mac."))
    if "\\" in name or any(ord(character) < 32 for character in name):
        raise ValueError(tr(
            "PDF 文件名包含电子纸不支持的字符。请重命名后再上传。",
            "The PDF filename contains characters the Digital Paper does not support. Rename it before uploading.",
        ))
    parts = parent.split("/")
    if parts[0] != "Document" or any(part in ("", ".", "..") for part in parts):
        raise ValueError(tr(
            "请选择电子纸 Document 下的目标文件夹。",
            "Select a destination folder under Document on the Digital Paper.",
        ))

    folder = verify_response(device._get_endpoint(f"/resolve/entry/path/{quote_plus(parent)}"),
                             tr("读取目标文件夹", "read the destination folder"), 200).json()
    folder_id = folder.get("entry_id") if isinstance(folder, dict) else None
    if (not isinstance(folder, dict) or folder.get("entry_type") != "folder"
            or folder.get("entry_path") not in (parent, parent + "/")
            or not isinstance(folder_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", folder_id)):
        raise ValueError(tr("目标文件夹已变更，请重新读取目录。", "The destination folder has changed. Reload the directory."))

    destination = f"{parent}/{name}"
    lookup = f"/resolve/entry/path/{quote_plus(destination)}"
    with source.open("rb") as pdf:
        if b"%PDF-" not in pdf.read(1024):
            raise ValueError(tr("所选文件缺少 PDF 文件头。", "The selected file has no PDF header."))
        pdf.seek(0)
        expected = file_digest(pdf, "sha256").digest()
        pdf.seek(0)
        existing = device._get_endpoint(lookup)
        if existing.status_code == 200:
            raise UploadNameConflict()
        verify_response(existing, tr("检查目标文件名", "check the destination filename"), 404)

        # This endpoint rejects duplicates even if a second client creates one after our lookup.
        try:
            response = device._post_endpoint("/documents2", data={
                "file_name": name, "parent_folder_id": folder_id, "document_source": "",
            })
        except RequestException as error:
            raise ValueError(tr(
                "未收到电子纸的创建结果。请刷新文件列表后再试。",
                "The Digital Paper did not report the result of the file creation. Refresh the file list before trying again.",
            )) from error
        if response.status_code == 408:
            raise ValueError(tr(
                "创建文件超时。请刷新文件列表后再试。",
                "The file creation request timed out. Refresh the file list before trying again.",
            ))
        if response.status_code == 400:
            try:
                detail = response.json()
            except ValueError:
                detail = None
            if isinstance(detail, dict) and str(detail.get("error_code")) == "40007":
                raise UploadNameConflict()
        created = verify_response(response, tr("创建 PDF", "create the PDF"), 200).json()
        document_id = created.get("document_id") if isinstance(created, dict) else None
        if not isinstance(document_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", document_id):
            raise ValueError(tr(
                "电子纸未返回有效的文件 ID。请刷新文件列表。",
                "The Digital Paper did not return a valid file ID. Refresh the file list.",
            ))

        file_endpoint = f"/documents/{document_id}/file"
        rejected = False
        issue = None
        try:
            response = device._put_endpoint(file_endpoint, files={"file": (quote_plus(name), pdf, "rb")})
            rejected = response.status_code in (400, 403, 404, 507)
            receipt = verify_response(response, tr("传输 PDF", "transfer the PDF"), 200).json()
            if receipt.get("completed") != "yes":
                issue = tr(
                    "电子纸尚未确认收到完整的 PDF。",
                    "The Digital Paper has yet to confirm that it received the complete PDF.",
                )
        except RequestException:
            issue = tr("传输 PDF 时连接中断。", "The connection was interrupted during the PDF transfer.")
        except (ValueError, AttributeError) as error:
            issue = str(error)
        finally:
            # Requests retains its multipart buffer in the response's prepared request.
            response = None

    try:
        entry = verify_response(device._get_endpoint(lookup), tr("读回 PDF 路径", "read back the PDF path"), 200).json()
        if (entry.get("entry_id") != document_id or entry.get("entry_path") != destination
                or entry.get("entry_type") != "document"):
            raise ValueError(tr(
                "电子纸返回的 PDF 路径或 ID 与上传结果不符。",
                "The PDF path or ID returned by the Digital Paper did not match the upload.",
            ))
        stored = verify_response(device._get_endpoint(file_endpoint), tr("读回 PDF", "read back the PDF"), 200).content
        if sha256(stored).digest() != expected:
            raise ValueError(tr(
                "读回的 PDF 内容与本地文件不一致。",
                "The PDF retrieved from the Digital Paper differs from the local file.",
            ))
    except (RequestException, ValueError, AttributeError) as error:
        # Only roll back our own new, still-empty entry after a definite rejection.
        if rejected and discard_empty_upload(device, lookup, document_id):
            raise ValueError(tr(
                f"{issue or '上传被拒绝。'} 已清理本次创建的空文件。",
                f"{issue or 'The upload was rejected.'} The empty file created for this upload was removed.",
            )) from error
        detail = issue or (tr(
            "无法读回 PDF。",
            "Could not read the PDF back from the device.",
        ) if isinstance(error, RequestException) else str(error))
        raise ValueError(tr(
            f"{detail} 请刷新文件列表确认后再试。",
            f"{detail} Refresh the file list and check before trying again.",
        )) from error
    return entry


def discard_empty_upload(device, lookup, document_id):
    try:
        response = device._get_endpoint(lookup)
        if response.status_code == 404:
            return True
        entry = verify_response(response, tr("读取未完成的 PDF", "read the incomplete PDF"), 200).json()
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
        raise ValueError(tr(
            "Mac 上已保存配对凭据。请先使用“连接”读取这台电子纸。",
            "Pairing credentials are already saved on this Mac. Use “Connect” to access this Digital Paper.",
        ))

    device = new_device(address)

    def read_pin(_prompt):
        send("pin")
        pin = sys.stdin.readline().strip()
        if not pin.isascii() or not pin.isdigit():
            raise ValueError(tr("请输入电子纸显示的数字 PIN。", "Enter the numeric PIN shown on the Digital Paper."))
        return pin

    def check_response(response, **_kwargs):
        if response.url.endswith("/register/cleanup") and not response.ok:
            raise ValueError(tr(
                "无法清理电子纸的配对会话。请唤醒电子纸后再试。",
                "Could not clear the Digital Paper pairing session. Wake the device and try again.",
            ))
        response.raise_for_status()

    device.session.hooks["response"].append(check_response)

    # Upstream prompts via the input name in its module. Keep the PIN off the command line.
    dptrp1.input = read_pin
    try:
        credentials = device.register()
    except (RequestException, KeyError) as error:
        raise ValueError(tr(
            "电子纸配对失败。请检查连接并使用屏幕上新显示的 PIN 重试。",
            "Pairing failed. Check the connection and try again with the new PIN shown on the Digital Paper.",
        )) from error
    finally:
        del dptrp1.input

    if not credentials:
        raise ValueError(tr(
            "电子纸配对失败。请使用屏幕上新显示的 PIN 重试。",
            "Pairing failed. Try again with the new PIN shown on the Digital Paper.",
        ))
    _, key, client_id = credentials
    device.authenticate(client_id, key.encode())
    try:
        install_credentials(client_file, key_file, client_id, key)
    except FileExistsError as error:
        raise ValueError(tr(
            "配对期间发现另一份配对凭据。请使用“连接”验证现有配对。",
            "Other pairing credentials were found during pairing. Use “Connect” to verify the existing pairing.",
        )) from error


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
    upload.add_argument("--file", help=tr(
        "单个 PDF 的路径，省略时从标准输入读取路径数组",
        "Path to a single PDF. If omitted, read an array of paths from standard input.",
    ))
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
                    raise ValueError(tr("请输入有效的日期和时间。", "Enter a valid date and time.")) from error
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
                    raise ValueError(tr("请选择至少一份要上传的 PDF。", "Select at least one PDF to upload."))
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
        send("error", code="pairingRequired", message=tr(
            "找不到这台 Mac 的配对凭据。请填写设备 IP 并进行配对。",
            "Pairing credentials were not found on this Mac. Enter the device IP address and pair the device.",
        ))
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
