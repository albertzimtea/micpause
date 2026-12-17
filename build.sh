#!/bin/bash
# Builds MicPause.app (menu bar app for the music laptop) with the mic watcher
# for the other laptop bundled inside it.
set -euo pipefail
cd "$(dirname "$0")"
rm -rf build && mkdir -p build
APP=build/MicPause.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Mic watcher for the other laptop (Apple silicon; this toolchain cannot build Intel).
swiftc -O -target arm64-apple-macos13 -o "$APP/Contents/Resources/micwatch" micwatch.swift
codesign -s - -f "$APP/Contents/Resources/micwatch"

swiftc -O -o "$APP/Contents/MacOS/MicPause" MicPause.swift

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>MicPause</string>
    <key>CFBundleIdentifier</key><string>com.micpause.app</string>
    <key>CFBundleExecutable</key><string>MicPause</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
    <key>NSAppleEventsUsageDescription</key><string>MicPause pauses and resumes Spotify and YouTube while you talk to Claude on your other laptop.</string>
</dict>
</plist>
EOF

codesign -s - -f "$APP"
echo "Built $APP"
