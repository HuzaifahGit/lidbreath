#!/bin/zsh
# Builds LidBreath, installs it as ~/Applications/LidBreath.app, and starts it at login.
# Run again after changing the code. Uninstall: ./install.sh --uninstall
set -euo pipefail

APP="$HOME/Applications/LidBreath.app"
LABEL="local.lidbreath"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/LidBreath.log"
cd "$(dirname "$0")"

# Stop the running copy first; it hands the logo back to macOS as it quits.
launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
pkill -TERM -x LidBreath 2>/dev/null || true
sleep 1

if [[ "${1:-}" == "--uninstall" ]]; then
    rm -f "$AGENT"
    [[ -d "$APP" ]] && mv "$APP" "$HOME/.Trash/LidBreath $(date +%Y%m%d-%H%M%S).app"
    echo "LidBreath removed (app moved to the Trash)."
    exit 0
fi

swift build -c release
mkdir -p "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cp .build/release/LidBreath "$APP/Contents/MacOS/LidBreath"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$LABEL</string>
    <key>CFBundleName</key><string>LidBreath</string>
    <key>CFBundleExecutable</key><string>LidBreath</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"

cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/LidBreath</string></array>
    <key>RunAtLoad</key><true/>
    <!-- Restart after a crash, but not after you quit it from the menu. -->
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardOutPath</key><string>$LOG</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST

launchctl bootstrap "gui/$UID" "$AGENT"
echo "Installed: $APP (starts at login, log: $LOG)"
