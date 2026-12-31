#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
app="$PWD/dist/SingScope.app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/SingScope" "$app/Contents/MacOS/"
cp Info.plist "$app/Contents/"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app"
