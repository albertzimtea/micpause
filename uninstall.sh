#!/bin/bash
# Removes MicPause from the music laptop.
pkill -x MicPause 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.micpause.app.plist"
rm -rf "$HOME/Applications/MicPause.app" "$HOME/Library/Application Support/MicPause"
echo "MicPause removed."
