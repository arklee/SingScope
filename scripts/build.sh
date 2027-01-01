#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Pass the SDK to clang during linking too. Otherwise Swift Build can record
# the deployment target as the SDK, opting AppKit into legacy control styles.
swift build -c release -Xswiftc -Xclang-linker -Xswiftc "-isysroot$(xcrun --sdk macosx --show-sdk-path)"
for src in scripts/core.sh scripts/monitor-overlay.py packaging/monitor/*.go; do
    if [[ ! -x .build/sing-box || "$src" -nt .build/sing-box ]]; then scripts/core.sh; break; fi
done
.build/sing-box version | grep -q 'with_clash_api' || { echo "Run scripts/core.sh first" >&2; exit 1; }
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/SingScope.app"
bin_path="$(swift build -c release --show-bin-path)"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources}
cp "$bin_path/SingScope" "$app/Contents/MacOS/"
cp "$bin_path/TunnelDaemon" "$app/Contents/Helpers/TunnelDaemon"
cp .build/sing-box "$app/Contents/Helpers/sing-box"
cp "${SINGBOX_SOURCE:-../sing-box}/LICENSE" "$app/Contents/Resources/sing-box-LICENSE"
cp packaging/helper-ctl.sh "$app/Contents/Resources/helper-ctl.sh"
chmod 755 "$app/Contents/Resources/helper-ctl.sh" "$app/Contents/Helpers/TunnelDaemon" "$app/Contents/Helpers/sing-box"
while IFS= read -r rpath; do
    [[ "$rpath" == /usr/lib/swift ]] || install_name_tool -delete_rpath "$rpath" "$app/Contents/Helpers/TunnelDaemon"
done < <(otool -l "$app/Contents/Helpers/TunnelDaemon" | awk '/cmd LC_RPATH/{getline;getline;print $2}')
mkdir "$stage/SingScope.iconset"
swift scripts/icon.swift "$stage/SingScope.iconset"
iconutil -c icns "$stage/SingScope.iconset" -o "$app/Contents/Resources/SingScope.icns"
cp Info.plist "$app/Contents/"
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app/Contents/Helpers/sing-box"
codesign --force --options runtime --identifier "local.arkli.SingScope.tunnel" --sign "${SIGN_IDENTITY:--}" "$app/Contents/Helpers/TunnelDaemon"
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --deep --strict "$app"
if [[ -e dist/SingScope.app ]]; then mv dist/SingScope.app "$stage/previous.app"; fi
if ! mv "$app" dist/; then
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" dist/SingScope.app; fi
    exit 1
fi
rm -f dist/SingScope-Tunnel.pkg dist/Remove-SingScope-Tunnel.pkg
echo "$PWD/dist/SingScope.app"
