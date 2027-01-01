#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
mkdir -p .build
cd "${SINGBOX_SOURCE:-../sing-box}"
python3 "$root/scripts/monitor-overlay.py"
go build -overlay "$root/.build/monitor-overlay/overlay.json" -trimpath -tags with_clash_api,with_quic,with_utls -ldflags "-s -w -X github.com/sagernet/sing-box/constant.Version=$(git describe --tags --always)" -o "$root/.build/sing-box" ./cmd/sing-box
"$root/.build/sing-box" version
