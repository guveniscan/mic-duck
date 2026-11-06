#!/bin/bash
# Builds mic-duck and installs it as a LaunchAgent that starts at login.
# Any arguments are saved as settings, e.g. ./install.sh --level 0 --delay 2
set -euo pipefail

LABEL="com.github.guveniscan.mic-duck"
BIN_DIR="$HOME/.local/bin"
BIN="$BIN_DIR/mic-duck"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/mic-duck.log"

cd "$(dirname "$0")"

if ! command -v swiftc >/dev/null; then
    echo "swiftc not found. Install the Xcode command line tools: xcode-select --install" >&2
    exit 1
fi

echo "Building..."
mkdir -p "$BIN_DIR"
swiftc -O main.swift -o "$BIN"

# Save any settings (and validate them) before installing.
"$BIN" "$@" --set

mkdir -p "$(dirname "$PLIST")"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl enable "gui/$(id -u)/$LABEL"
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo "Installed. mic-duck is in your menu bar and will start at login."
echo "Log: $LOG"
