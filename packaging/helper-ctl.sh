#!/bin/sh
set -eu

label=local.arkli.SingScope.tunnel
dir="/Library/PrivilegedHelperTools/$label"
plist="/Library/LaunchDaemons/$label.plist"

wait_for_exit() {
    if /bin/launchctl print "system/$label" >/dev/null 2>&1; then
        pid=$(/bin/launchctl print "system/$label" | /usr/bin/awk '$1=="pid" && $2=="=" && $3~/^[0-9]+$/ {print $3; exit}')
        /bin/launchctl bootout "system/$label" >/dev/null 2>&1 || true
        n=0
        while /bin/launchctl print "system/$label" >/dev/null 2>&1 || { test -n "${pid:-}" && kill -0 "$pid" 2>/dev/null; }; do
            n=$((n+1))
            test "$n" -lt 25 || { echo "Timed out waiting for old TUN helper to exit." >&2; exit 1; }
            /bin/sleep 1
        done
    fi
}

case "${1:-}" in
    install)
        test "$#" -eq 3 || { echo "Usage: helper-ctl.sh install <uid> <digest>" >&2; exit 64; }
        uid="$2"
        digest="$3"

        case "$uid" in
            ''|*[!0-9]*) echo "Invalid UID." >&2; exit 64 ;;
        esac
        test "$uid" -ge 501 || { echo "UID must be >= 501." >&2; exit 64; }

        echo "$digest" | /usr/bin/grep -Eq '^(leaf-)?[0-9a-fA-F]{40}$' || {
            echo "Invalid signing digest." >&2
            exit 64
        }

        script_dir=$(cd "$(dirname "$0")" && pwd)
        src=$(cd "$script_dir/../Helpers" && pwd)

        test ! -L "$src/TunnelDaemon" && test -f "$src/TunnelDaemon" &&
        test ! -L "$src/sing-box" && test -f "$src/sing-box" || {
            echo "Helper binaries missing or invalid in app bundle." >&2
            exit 66
        }

        wait_for_exit

        /bin/mkdir -p "$dir"
        /usr/sbin/chown root:wheel "$dir"
        /bin/chmod 755 "$dir"

        /usr/bin/install -o root -g wheel -m 755 "$src/TunnelDaemon" "$dir/TunnelDaemon"
        /usr/bin/install -o root -g wheel -m 755 "$src/sing-box" "$dir/sing-box"

        tmp_plist=$(/usr/bin/mktemp "$dir/.plist.XXXXXX")
        trap '/bin/rm -f "$tmp_plist"' EXIT
        cat > "$tmp_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>$dir/TunnelDaemon</string>
<string>$uid</string><string>$digest</string>
</array>
<key>EnvironmentVariables</key><dict><key>SINGSCOPE_HELPER_PROTOCOL</key><string>3</string></dict>
<key>MachServices</key><dict><key>$label</key><true/></dict>
<key>ExitTimeOut</key><integer>20</integer>
<key>Umask</key><integer>63</integer>
</dict></plist>
PLIST
        /usr/bin/plutil -lint "$tmp_plist" >/dev/null
        /usr/bin/install -o root -g wheel -m 644 "$tmp_plist" "$plist"
        /bin/launchctl bootstrap system "$plist"
        ;;
    uninstall)
        wait_for_exit
        if test -f "$dir/dns-backup.json"; then
            /bin/launchctl bootstrap system "$plist" >/dev/null 2>&1 || true
            echo "仍有 DNS 备份，请先修复网络设置，再卸载助手。" >&2
            exit 1
        fi
        /bin/rm -f "$plist" "$dir/TunnelDaemon" "$dir/sing-box" "$dir/$label.plist"
        /bin/rmdir "$dir" 2>/dev/null || true
        /usr/sbin/pkgutil --forget "$label" >/dev/null 2>&1 || true
        ;;
    *)
        echo "Usage: helper-ctl.sh {install|uninstall}" >&2
        exit 64
        ;;
esac
