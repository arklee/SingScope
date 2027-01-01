#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
if [[ ! -x .build/sing-box ]]; then scripts/core.sh; fi
.build/sing-box version | grep -q 'with_clash_api' || { echo "Run scripts/core.sh first" >&2; exit 1; }
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/SingScope.app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources}
cp "$(swift build -c release --show-bin-path)/SingScope" "$app/Contents/MacOS/"
cp .build/sing-box "$app/Contents/Helpers/"
cp "${SINGBOX_SOURCE:-../sing-box}/LICENSE" "$app/Contents/Resources/sing-box-LICENSE"
cp Info.plist "$app/Contents/"
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app/Contents/Helpers/sing-box"
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --deep --strict "$app"
scripts/package-tunnel.sh "$app" "$stage"
if [[ -e dist/SingScope.app ]]; then mv dist/SingScope.app "$stage/previous.app"; fi
if ! mv "$app" dist/; then
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" dist/SingScope.app; fi
    exit 1
fi
mv "$stage/"*.pkg dist/
echo "$PWD/dist/SingScope.app"
