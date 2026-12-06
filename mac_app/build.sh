#!/bin/bash
set -euo pipefail

source_dir=$(cd "$(dirname "$0")" && pwd)
project_dir=$(dirname "$source_dir")
app="$project_dir/Paper Desk.app"
feed_url=${PAPER_DESK_UPDATE_FEED_URL:-}
public_key=${PAPER_DESK_UPDATE_PUBLIC_KEY:-}

if [ -n "$feed_url" ] || [ -n "$public_key" ]; then
    if [[ ! "$feed_url" =~ ^https://[^/[:space:]]+(/[^[:space:]]*)?$ ]] ||
       [[ ! "$public_key" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
        echo '启用更新需要 HTTPS appcast 地址和 Base64 编码的 Sparkle EdDSA 公钥。' >&2
        exit 1
    fi
fi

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

sparkle_args=()
if [ -n "$feed_url" ]; then
    sparkle_version=2.10.1
    sparkle_sha256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
    sparkle_archive="$build_dir/Sparkle-$sparkle_version.tar.xz"
    if [ -n "${PAPER_DESK_SPARKLE_ARCHIVE:-}" ]; then
        cp "$PAPER_DESK_SPARKLE_ARCHIVE" "$sparkle_archive"
    else
        curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            "https://github.com/sparkle-project/Sparkle/releases/download/$sparkle_version/Sparkle-$sparkle_version.tar.xz" \
            --output "$sparkle_archive"
    fi
    if [ "$(shasum -a 256 < "$sparkle_archive" | cut -d ' ' -f 1)" != "$sparkle_sha256" ]; then
        echo 'Sparkle 发布包的 SHA-256 校验失败。' >&2
        exit 1
    fi
    mkdir -p "$contents/Frameworks"
    tar -xf "$sparkle_archive" -C "$contents/Frameworks" Sparkle.framework

    plutil -insert SUFeedURL -string "$feed_url" "$contents/Info.plist"
    plutil -insert SUPublicEDKey -string "$public_key" "$contents/Info.plist"
    plutil -insert SUEnableAutomaticChecks -bool YES "$contents/Info.plist"
    plutil -insert SUAllowsAutomaticUpdates -bool NO "$contents/Info.plist"
    plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$contents/Info.plist"
    plutil -insert SURequireSignedFeed -bool YES "$contents/Info.plist"
    plutil -insert SUSignedFeedFailureExpirationInterval -integer 0 "$contents/Info.plist"

    sparkle_args=(-D PAPER_DESK_SPARKLE -F "$contents/Frameworks" -framework Sparkle
        -Xlinker -rpath -Xlinker '@loader_path/../Frameworks')
fi

plutil -lint "$contents/Info.plist" "$resources/en.lproj/InfoPlist.strings" \
    "$resources/zh-Hans.lproj/InfoPlist.strings" >/dev/null
xcrun swiftc -parse-as-library -O \
    -target "$(uname -m)-apple-macos14.0" \
    -module-cache-path "$build_dir/swift-cache" \
    "$source_dir/PaperDesk.swift" "$source_dir/NetworkSettings.swift" "$source_dir/DeviceFolderPicker.swift" \
    "$source_dir/Localization.swift" \
    "${sparkle_args[@]+"${sparkle_args[@]}"}" \
    -o "$contents/MacOS/PaperDesk"
codesign --force --sign - "$staged_app"
codesign --verify --deep --strict "$staged_app"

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
