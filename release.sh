#!/bin/bash
# 빌드해서 GitHub 릴리스(v<버전>)로 올림. 먼저 VERSION 을 올리고 커밋·푸시해 둘 것.
# 패치 내용: notes/<버전>.md 가 있으면 그것, 없으면 마지막 커밋 메시지 본문.
set -euo pipefail
cd "$(dirname "$0")"
VER=$(cat VERSION)
NOTES=$(mktemp); trap 'rm -f "$NOTES"' EXIT
if [ -f "notes/$VER.md" ]; then cat "notes/$VER.md" > "$NOTES"; else git log -1 --format=%B > "$NOTES"; fi
grep -viE 'cl[a]ude|anthr[o]pic' "$NOTES" > "$NOTES.tmp" || true
mv "$NOTES.tmp" "$NOTES"
[ -n "$(tr -d '[:space:]' < "$NOTES")" ] || echo "- Radio Control $VER" > "$NOTES"
echo "── 패치 내용 ──"; cat "$NOTES"; echo "──────────────"
./build.sh
gh release create "v$VER" dist/RadioControl.dmg --title "Radio Control $VER" --notes-file "$NOTES"
