#!/bin/bash
set -euo pipefail

source_dir=$(cd "$(dirname "$0")" && pwd)
project_dir=$(dirname "$source_dir")
app="$project_dir/Paper Desk.app"

uv=$(command -v uv || true)
if [ -z "$uv" ]; then
    uv="$HOME/.local/bin/uv"
fi
if [ ! -x "$uv" ]; then
    echo '需要安装 uv 才能构建 Paper Desk。' >&2
    exit 1
fi

if ! python=$("$uv" python find --managed-python 3.12 2>/dev/null); then
    "$uv" python install 3.12
    python=$("$uv" python find --managed-python 3.12)
fi
python_home=$("$python" -c 'import sys; print(sys.base_prefix)')

build_dir=$(mktemp -d "$project_dir/.paperdesk-build.XXXXXXXX")
trap 'rm -rf "$build_dir"' EXIT
staged_app="$build_dir/Paper Desk.app"
contents="$staged_app/Contents"
resources="$contents/Resources"
runtime="$resources/Runtime"
mkdir -p "$contents/MacOS" "$runtime/bin"

# uv 的托管 Python 可以随 App 移动。整个运行时都在包内。
cp "$python" "$runtime/bin/python3"
ditto --norsrc --noextattr "$python_home/lib" "$runtime/lib"
site_packages=$("$runtime/bin/python3" -I -B -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
"$uv" pip install --python "$runtime/bin/python3" --target "$site_packages" 'dpt-rp1-py==0.1.20' 'pypdf==7.2.0'
"$runtime/bin/python3" -I -B -c 'import dptrp1.dptrp1, pypdf, ssl, zeroconf'

cp "$source_dir/Info.plist" "$contents/Info.plist"
cp "$source_dir/device_bridge.py" "$source_dir/network_bridge.py" "$source_dir/wifi_profiles.py" \
    "$source_dir/PaperDesk.icns" "$project_dir/export_notes.py" "$resources/"
ditto "$source_dir/en.lproj" "$resources/en.lproj"
ditto "$source_dir/zh-Hans.lproj" "$resources/zh-Hans.lproj"
plutil -lint "$contents/Info.plist" "$resources/en.lproj/InfoPlist.strings" \
    "$resources/zh-Hans.lproj/InfoPlist.strings" >/dev/null
xcrun swiftc -parse-as-library -O \
    -target "$(uname -m)-apple-macos14.0" \
    -module-cache-path "$build_dir/swift-cache" \
    "$source_dir/PaperDesk.swift" "$source_dir/NetworkSettings.swift" "$source_dir/DeviceFolderPicker.swift" \
    "$source_dir/Localization.swift" \
    -o "$contents/MacOS/PaperDesk"
codesign --force --sign - "$staged_app"
codesign --verify --strict "$staged_app"

if [ -e "$app" ]; then
    previous="$build_dir/previous.app"
    mv "$app" "$previous"
    if ! mv "$staged_app" "$app"; then
        mv "$previous" "$app"
        exit 1
    fi
else
    mv "$staged_app" "$app"
fi
printf '%s\n' "$app"
