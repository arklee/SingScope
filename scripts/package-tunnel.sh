#!/bin/bash
# Stage files only. Nothing is written to /Library by this build.
set -euo pipefail
cd "$(dirname "$0")/.."
app="$1"
out="$2"
label=local.arkli.SingScope.tunnel
uid=$(id -u)
[[ $uid -ge 501 ]] || { echo "Build as the intended local user"; exit 1; }
if [[ "${SIGN_IDENTITY:--}" == "-" ]]; then
    match=cdhash
    fingerprint=$(codesign -dvvv "$app" 2>&1 | awk -F= '/^CDHash=/{print $2}')
else
    match="certificate leaf ="
    codesign -d --extract-certificates "$out/signing-" "$app"
    fingerprint=$(shasum -a 1 "$out/signing-0" | awk '{print $1}')
fi
[[ $fingerprint =~ ^[0-9a-fA-F]{40}$ ]]
codesign --verify --strict -R="identifier \"local.arkli.SingScope\" and $match H\"$fingerprint\"" "$app"
if [[ "$match" != cdhash ]]; then fingerprint="leaf-$fingerprint"; fi
root="$out/payload"
tool="$root/TunnelDaemon"
plist="$root/$label.plist"
mkdir -p "$(dirname "$tool")" "$(dirname "$plist")"
cp "$(swift build -c release --show-bin-path)/TunnelDaemon" "$tool"
cp "$app/Contents/Helpers/sing-box" "$root/sing-box"
while IFS= read -r rpath; do
    [[ "$rpath" == /usr/lib/swift ]] || install_name_tool -delete_rpath "$rpath" "$tool"
done < <(otool -l "$tool" | awk '/cmd LC_RPATH/{getline;getline;print $2}')
codesign --force --options runtime --identifier "$label" --sign "${SIGN_IDENTITY:--}" "$tool"
codesign --verify --strict "$tool"
codesign --verify --strict "$root/sing-box"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>/Library/PrivilegedHelperTools/$label/TunnelDaemon</string>
<string>$uid</string><string>$fingerprint</string>
</array>
<key>MachServices</key><dict><key>$label</key><true/></dict>
<key>ExitTimeOut</key><integer>20</integer>
<key>Umask</key><integer>63</integer>
</dict></plist>
PLIST
plutil -lint "$plist"
pkgbuild --root "$root" --ownership recommended --install-location "/Library/PrivilegedHelperTools/$label" --scripts packaging/install \
    --identifier "$label" --version 0.7.1 "$out/SingScope-Tunnel.pkg"
pkgbuild --nopayload --scripts packaging/remove --identifier "$label.remove" \
    --version 0.7.1 "$out/Remove-SingScope-Tunnel.pkg"
