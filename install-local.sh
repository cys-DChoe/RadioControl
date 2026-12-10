#!/bin/bash
# 내 맥에만 설치 (확인용): 빌드 → 끄고 → 덮어쓰고 → 다시 켬. 빌드가 실패하면 기존 앱은 그대로
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
SRC="dist/Radio Control.app"
[ -x "$SRC/Contents/MacOS/RadioControl" ] || { echo "앱 없음 — 설치 안 함"; exit 1; }
DST="/Applications/Radio Control.app"
osascript -e 'quit app id "com.radiocontrol.app"' 2>/dev/null || true
sleep 1
rm -rf "$DST.new"; ditto "$SRC" "$DST.new"; rm -rf "$DST"; mv "$DST.new" "$DST"
open "$DST"
echo "설치: $DST ($(cat VERSION))"
