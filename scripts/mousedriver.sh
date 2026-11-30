#!/bin/bash
# Builds the mouse driver for UI tests once, at a fixed place, so its Accessibility
# permission (tied to the app and its signature) survives: don't rebuild it needlessly.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${MOUSEDRIVER_APP:-$HOME/Library/Application Support/HerdrMac/MouseDriver.app}"
mkdir -p "$APP/Contents/MacOS"
swiftc -O scripts/mousedriver/main.swift -o "$APP/Contents/MacOS/MouseDriver"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.herdr-mac.mousedriver</string>
<key>CFBundleName</key><string>MouseDriver</string>
<key>CFBundleExecutable</key><string>MouseDriver</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force -s - "$APP"
echo "$APP"
