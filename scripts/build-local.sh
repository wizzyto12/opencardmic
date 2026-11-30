#!/usr/bin/env bash
# Local unsigned .ipa build with xtool (no GitHub, no Apple login). Sign it with Sideloadly.
set -euo pipefail
cd "$(dirname "$0")/../xtool"
OUT="${1:-/mnt/c/Users/wizzy/Downloads/OpenCardMic.ipa}"
command -v xtool >/dev/null || { echo "xtool not installed"; exit 1; }
swift sdk list | grep -qx darwin || {
  echo "Darwin SDK missing. Put Xcode_27.1.xip in /mnt/c/Users/wizzy/Downloads and run:"
  echo "  xtool sdk install /mnt/c/Users/wizzy/Downloads/Xcode_27.1.xip"
  exit 1
}
start=$(date +%s)
xtool dev build --ipa -c release
IPA=$(find . -maxdepth 3 -name '*.ipa' -newer Package.swift | head -1)
[ -n "$IPA" ] || { echo "no .ipa produced"; exit 1; }
cp "$IPA" "$OUT"
echo "OK: $OUT ($(( $(date +%s) - start ))s)"
