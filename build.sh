#!/bin/sh
# Builds a universal (Apple silicon + Intel) LimoDrop.app and LimoDrop-<version>.dmg next to this script.
set -e
cd "$(dirname "$0")"
VERSION=$(cat version.txt)
swift build -c release --arch arm64 --arch x86_64
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/LimoDrop

APP=LimoDrop.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/"
# UI text: Korean by default, English for English-language Macs.
cp -R Localization/*.lproj "$APP/Contents/Resources/"
# App icon: made from docs/brand/icon.svg (see docs/brand).
cp Assets/AppIcon.icns "$APP/Contents/Resources/"
# adb is not bundled: the app finds a Homebrew or Android SDK adb, or downloads Google's platform-tools itself.
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
  <key>CFBundleLocalizations</key><array><string>ko</string><string>en</string></array>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>LimoDrop</string>
  <key>CFBundleIdentifier</key><string>app.limodrop</string>
  <key>CFBundleName</key><string>LimoDrop</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>LimoDrop finds and connects to phones with Wireless debugging on your Wi-Fi.</string>
</dict></plist>
EOF
codesign --force --deep -s - "$APP"

# DMG: the app plus an Applications shortcut to drag it onto.
DMG="LimoDrop-$VERSION.dmg"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "LimoDrop $VERSION" -srcfolder "$STAGE" -format UDZO -ov "$DMG" >/dev/null
rm -rf "$STAGE"
echo "Built $(pwd)/$APP and $(pwd)/$DMG"
