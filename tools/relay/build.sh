#!/bin/bash
# 编译 Windows 版 SimVoice 阿里云中转（北京）：bash tools/relay/build.sh → build/relay/SimVoiceRelay.exe
set -euo pipefail
cd "$(dirname "$0")"
OUT=../../build/relay
mkdir -p "$OUT"
MASTER="https://$(python3 ../../vps/scripts/configure.py get api.host)"   # 登录窗口默认填的主控地址
go vet ./...
GOOS=windows GOARCH=amd64 go vet ./...
# 把 manifest（管理员 + 新版控件）和图标（与 App 同一标志）编进 exe
go run github.com/akavel/rsrc@v0.10.2 -manifest node.manifest -ico icon.ico -arch amd64 -o rsrc_windows_amd64.syso
GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui -X main.defaultServer=$MASTER" -o "$OUT/SimVoiceRelay.exe" .
rm -f rsrc_windows_amd64.syso
shasum -a 256 "$OUT/SimVoiceRelay.exe"
