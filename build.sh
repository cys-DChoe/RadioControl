#!/bin/bash
# Radio Control.app 빌드 → dist/Radio Control.app, dist/RadioControl.dmg
# 서명: 키체인에 "Mission Slider Signing" 인증서가 있으면 그걸로 (같은 인증서면 다시 빌드해도 오디오 녹음 권한이 유지됨), 없으면 임시 서명
set -euo pipefail
cd "$(dirname "$0")"
VER=$(cat VERSION)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
rm -rf dist && mkdir -p dist
ID="Mission Slider Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$ID\""; then SIGN_ID="$ID"; else SIGN_ID="-"; echo "서명: 임시(ad-hoc)"; fi
APP="$WORK/Radio Control.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun clang -arch arm64 -arch x86_64 -fobjc-arc -O2 -mmacosx-version-min=14.4 \
  -framework Cocoa -framework ApplicationServices -framework ServiceManagement -framework Security -framework CoreAudio -framework AudioToolbox \
  -o "$APP/Contents/MacOS/RadioControl" src/main.m src/audio.m src/update.m src/volume_step.m
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.radiocontrol.app</string>
  <key>CFBundleName</key><string>Radio Control</string>
  <key>CFBundleExecutable</key><string>RadioControl</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VER</string>
  <key>CFBundleVersion</key><string>$VER</string>
  <key>LSMinimumSystemVersion</key><string>14.4</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>앱마다 소리 크기를 바꾸려면 그 앱의 소리를 받아서 줄인 뒤 다시 내보내야 합니다. 소리는 저장하거나 보내지 않습니다.</string>
</dict></plist>
PL
xattr -cr "$APP"
codesign --force --sign "$SIGN_ID" --identifier com.radiocontrol.app "$APP"
codesign --verify "$APP"
ditto "$APP" "dist/Radio Control.app"
mkdir -p "$WORK/dmg" && ditto "$APP" "$WORK/dmg/Radio Control.app" && ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname "Radio Control" -srcfolder "$WORK/dmg" -ov -format UDZO dist/RadioControl.dmg
echo "만듦: dist/RadioControl.dmg (버전 $VER)"
