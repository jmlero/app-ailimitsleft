#!/bin/bash
# Builds ailimitsleft.app, installs it in ~/Applications and starts it.
set -euo pipefail
cd "$(dirname "$0")"

NAME="ailimitsleft"

swift build -c release

APP="build/$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp ".build/release/$NAME" "$APP/Contents/MacOS/$NAME"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>local.ailimitsleft</string>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"

# The Claude Code status line script goes to the app's own folder (see README, "Real Claude limits").
SUPPORT="$HOME/Library/Application Support/$NAME"
mkdir -p "$SUPPORT"
cp scripts/claude-statusline.sh "$SUPPORT/claude-statusline.sh"

# Stop the running copy, then replace it.
if pkill -ix "$NAME" 2>/dev/null; then
  while pgrep -ix "$NAME" >/dev/null; do sleep 0.2; done
fi
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/$NAME.app"
cp -R "$APP" "$HOME/Applications/"
open "$HOME/Applications/$NAME.app"
echo "Installed and started: ~/Applications/$NAME.app"
