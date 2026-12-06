# /// script
# requires-python = ">=3.9"
# dependencies = ["dpt-rp1-py==0.1.20"]
# ///

import argparse
import os
import sys
from functools import partial
from pathlib import Path, PurePosixPath
from tempfile import TemporaryDirectory


def tr(chinese, english):
    return english if os.environ.get("PAPER_DESK_LANGUAGE") == "en" else chinese


class MissingCredentials(ValueError):
    pass


def new_device(address, timeout=(10, 60)):
    from dptrp1.dptrp1 import DigitalPaper

    device = DigitalPaper(addr=address, quiet=True)
    if not device.addr:
        raise ValueError(tr("找不到电子纸，请确认设备已连接，或使用 --addr 指定 IP 地址",
                            "Digital Paper was not found. Check the connection or specify its IP address with --addr."))
    device.session.send = partial(device.session.send, timeout=timeout)
    return device


def connect_device(address, timeout=(10, 60)):
    from dptrp1.dptrp1 import find_auth_files

    client_id_file, key_file = map(Path, find_auth_files())
    if not (client_id_file.is_file() and key_file.is_file()):
        raise MissingCredentials(tr("找不到配对凭据，请先运行 uvx --from dpt-rp1-py==0.1.20 dptrp1 register",
                                    "Pairing credentials were not found. Run uvx --from dpt-rp1-py==0.1.20 dptrp1 register first."))
    device = new_device(address, timeout=timeout)
    device.authenticate(client_id_file.read_text().strip(), key_file.read_bytes())
    return device


def list_pdf_entries(device, source=None, notes_only=False):
    if source is None:
        entries = device.list_documents()
    else:
        entries = device.traverse_folder_recursively(str(source))

    documents = {}
    for entry in entries:
        if entry["entry_type"] != "document":
            continue
        path = entry["entry_path"]
        is_note = entry.get("document_type") == "note"
        if path.lower().endswith(".pdf") and (is_note or not notes_only):
            documents[path] = entry
    return [documents[path] for path in sorted(documents)]


def list_pdf_documents(device, source=None, notes_only=False):
    return [(entry["entry_path"], entry.get("document_type") == "note")
            for entry in list_pdf_entries(device, source, notes_only)]


def device_path(value):
    path = PurePosixPath(value)
    if path.parts[:1] != ("Document",) or ".." in path.parts:
        raise ValueError(tr("设备路径必须从 Document 开始", "Device paths must start with Document."))
    return path


def save_pdf(device, remote_path, target, overwrite):
    if not overwrite and (target.exists() or target.is_symlink()):
        return False

    content = device.download(remote_path)
    if not content.startswith(b"%PDF-"):
        raise ValueError(tr("设备返回的内容缺少 PDF 文件头", "The file from Digital Paper is missing a PDF header."))

    target.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix=".dpt-export-", dir=target.parent) as directory:
        staged = Path(directory) / "download.pdf"
        staged.write_bytes(content)
        if overwrite:
            staged.replace(target)
        else:
            try:
                os.link(staged, target)
            except FileExistsError:
                return False
    return True


def export_pdf(device, remote_path, output, overwrite):
    relative = device_path(remote_path).relative_to("Document")
    target = output.joinpath(*relative.parts)
    if not target.parent.resolve().is_relative_to(output):
        raise ValueError(tr("本地路径指向导出目录之外", "The local path points outside the export folder."))
    return target, save_pdf(device, remote_path, target, overwrite)


def main():
    parser = argparse.ArgumentParser(description=tr("从索尼电子纸导出原始 PDF", "Export original PDFs from Sony Digital Paper"))
    parser.add_argument("--addr", help=tr("设备 IP 地址，省略时自动发现", "Device IP address. Omit to discover automatically."))
    parser.add_argument("--source", help=tr("指定 Document 下的 PDF 或文件夹，省略时选择设备标记的笔记",
                                            "PDF or folder under Document. Omit to select files marked as notes by the device."))
    parser.add_argument("--list", action="store_true", help=tr("只列出匹配的设备路径", "List matching device paths"))
    parser.add_argument("--overwrite", action="store_true", help=tr("覆盖本地同名 PDF", "Replace local PDFs with the same name"))
    parser.add_argument("output", nargs="?", type=Path, help=tr("导出目录，默认为 ./exports", "Export folder (default: ./exports)"))
    args = parser.parse_args()

    from dptrp1.dptrp1 import DigitalPaperException
    from requests import RequestException

    device_errors = (DigitalPaperException, RequestException, KeyError, OSError, ValueError)
    try:
        source = device_path(args.source) if args.source is not None else None
        device = connect_device(args.addr)
        paths = [path for path, _ in list_pdf_documents(device, source, notes_only=source is None)]
    except device_errors as error:
        print(tr(f"读取设备失败：{error}", f"Could not read from Digital Paper: {error}"), file=sys.stderr)
        return 1

    if not paths:
        print(tr("未找到匹配的 PDF。可用 --source Document/Note 查看默认笔记目录。",
                 "No matching PDFs found. Use --source Document/Note to check the default notes folder."), file=sys.stderr)
    if args.list:
        for remote_path in paths:
            print(remote_path)
        return 0

    output = (args.output or Path("exports")).expanduser().resolve()
    failed = False
    for remote_path in paths:
        try:
            target, saved = export_pdf(device, remote_path, output, args.overwrite)
            if saved:
                print(tr(f"已导出 {target}", f"Exported {target}"))
            else:
                print(tr(f"已跳过现有文件 {target}", f"Skipped existing file {target}"))
        except device_errors as error:
            print(tr(f"导出 {remote_path} 失败：{error}", f"Could not export {remote_path}: {error}"), file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
