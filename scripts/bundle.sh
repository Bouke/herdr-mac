#!/usr/bin/env bash
# Builds HerdrMac and wraps it in build/release/HerdrMac.app, or build/debug/HerdrMacDebug.app.
# `scripts/bundle.sh [debug|release]`.
# One folder per config: a debug build is an app of its own (its own bundle id), and macOS
# (Notifications, LaunchServices) remembers apps by where they are; one path holding both
# showed the release under the debug build's name.
set -euo pipefail
CONFIG=${1:-release}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
[ -d Vendor/GhosttyKit.xcframework ] || scripts/ghosttykit.sh
swift build -c "$CONFIG" --product HerdrMac
swift build -c "$CONFIG" --product herdr-mac-attach
BIN=$(swift build -c "$CONFIG" --show-bin-path)/HerdrMac
# A debug build has a name of its own: it sits next to the release in Applications, and the
# menu bar and Activity Monitor tell them apart.
BUNDLE=HerdrMac
[ "$CONFIG" = debug ] && BUNDLE=HerdrMacDebug
APP=${APP:-build/$CONFIG/$BUNDLE.app}
# Version from VERSION; the build number (date and time, to the second: two publishes in a
# minute got one number, and a Mac with the first never saw the second) orders releases for
# auto-update. Longer than the old minute numbers, so always above them.
VERSION=$(cat VERSION)
BUILD=${BUILD:-$(date +%Y%m%d%H%M%S)}
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/HerdrMac"
# The attach relay each terminal surface runs (see Sources/herdr-mac-attach).
cp "$(dirname "$BIN")/herdr-mac-attach" "$APP/Contents/MacOS/herdr-mac-attach"
# The Liquid Glass icon (Icon Composer's Resources/AppIcon.icon): Assets.car for macOS 26,
# plus the AppIcon.icns actool renders from it for older readers.
# Debug builds (test copies) get a red one, to tell them from the real app in the Dock.
ICON=$ROOT/Resources/AppIcon.icon
if [ "$CONFIG" = debug ]; then
  ICON="$(mktemp -d -t herdr-icon.XXXXXX)/AppIcon.icon"
  cp -R Resources/AppIcon.icon "$ICON"
  sed -i '' -e 's/srgb:0.56078,0.86275,0.35294,1.00000/srgb:0.98039,0.45098,0.40000,1.00000/' \
            -e 's/srgb:0.09020,0.56078,0.32157,1.00000/srgb:0.72157,0.10980,0.14902,1.00000/' "$ICON/icon.json"
fi
# Absolute paths: actool hands the work to a resident Xcode service, which reads relative
# ones from the folder of whichever project started it.
xcrun actool "$ICON" --compile "$(cd "$APP/Contents/Resources" && pwd)" --app-icon AppIcon --platform macosx \
  --minimum-deployment-target 26.0 --output-partial-info-plist "$(mktemp -t actool.XXXXXX)" >/dev/null
# Licenses travel with the app (Ghostty's MIT notice must accompany libghostty).
cp LICENSE NOTICE "$APP/Contents/Resources/"
# Debug builds (test copies) are an app of their own: their own settings, notifications that
# open them when clicked (not the installed release), their own permission prompts.
ID=local.herdr-mac.prototype NAME="Herdr (Mac prototype)"
[ "$CONFIG" = debug ] && ID=$ID.debug NAME="$NAME (debug)"
# Session links (herdr-mac://terminal/t7); a debug build has its own, as its own bundle id.
SCHEME=herdr-mac
[ "$CONFIG" = debug ] && SCHEME=herdr-mac-debug
cat > "$APP/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$BUNDLE</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>HerdrMac</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Connect to Machine lists the Macs on this network you can log in to.</string>
  <key>NSBonjourServices</key><array><string>_ssh._tcp</string></array>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>Herdr session</string>
    <key>CFBundleURLSchemes</key><array><string>$SCHEME</string></array>
  </dict></array>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
touch "$APP" # Finder and the Dock pick up a changed icon
echo "$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
