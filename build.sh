#!/bin/bash
# Builds InterviewCopilot.app next to this script (ad-hoc signed).
set -euo pipefail
cd "$(dirname "$0")"
DIR="$(pwd)"
APP="$DIR/InterviewCopilot.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macos14.2 \
  -framework AppKit -framework CoreAudio -framework AVFoundation -framework Carbon -framework ApplicationServices -framework WebKit \
  app/AudioTap.swift app/Sender.swift app/Process.swift app/Settings.swift app/Overlay.swift app/Snapshot.swift app/main.swift -o "$APP/Contents/MacOS/InterviewCopilot"

mkdir -p "$APP/Contents/Resources/web"
cp app/web/coach.html app/web/marked.min.js app/web/mermaid.min.js "$APP/Contents/Resources/web/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.interviewcopilot</string>
  <key>CFBundleName</key><string>Interview Copilot</string>
  <key>CFBundleDisplayName</key><string>Interview Copilot</string>
  <key>CFBundleExecutable</key><string>InterviewCopilot</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Interview Copilot transcribes your own voice as the "Я" side of the mock interview.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Interview Copilot listens to the call's audio to show live captions locally.</string>
  <key>ZCProjectDir</key><string>$DIR</string>
</dict>
</plist>
PLIST

# Stable identity (see make-signing-cert.sh) keeps macOS permissions across rebuilds; else ad-hoc.
signed=""
for ID in "InterviewCopilot Local" "ZoomCaptions Local"; do     # second: certificate made before the rename
  if security find-certificate -c "$ID" >/dev/null 2>&1 && codesign --force --sign "$ID" "$APP" 2>/dev/null; then
    signed="$ID"; break
  fi
done
if [ -n "$signed" ]; then
  echo "signed with \"$signed\""
else
  codesign --force --sign - "$APP"
  echo "signed ad-hoc (permissions reset on every rebuild; run ./make-signing-cert.sh once to fix)"
fi
echo "built $APP"
