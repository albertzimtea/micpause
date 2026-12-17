#!/bin/bash
# Builds MicPause, installs it into ~/Applications on the music laptop,
# sets it to start at login, and launches it.
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
pkill -x MicPause 2>/dev/null || true
rm -rf "$HOME/Applications/MicPause.app"
cp -R build/MicPause.app "$HOME/Applications/MicPause.app"
cat > "$HOME/Library/LaunchAgents/com.micpause.app.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.micpause.app</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-g</string>
        <string>$HOME/Applications/MicPause.app</string>
    </array>
    <key>RunAtLoad</key><true/>
</dict>
</plist>
PLIST
open -g "$HOME/Applications/MicPause.app"
echo "MicPause is in the menu bar. Use its menu to copy the setup command for the other laptop."
