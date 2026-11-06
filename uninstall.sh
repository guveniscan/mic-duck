#!/bin/bash
# Stops mic-duck and removes the LaunchAgent and binary.
set -uo pipefail

LABEL="com.github.guveniscan.mic-duck"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/.local/bin/mic-duck"
defaults delete "$LABEL" 2>/dev/null

echo "mic-duck uninstalled."
