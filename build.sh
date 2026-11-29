#!/bin/sh
# Builds DroidSync.app next to this script.
set -e
cd "$(dirname "$0")"
swift build -c release
APP=DroidSync.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/DroidSync "$APP/Contents/MacOS/"
for a in /opt/homebrew/bin/adb /usr/local/bin/adb "$HOME/Library/Android/sdk/platform-tools/adb" /Applications/AndroidFileSync.app/Contents/Resources/adb; do
  if [ -x "$a" ]; then cp "$a" "$APP/Contents/Resources/adb"; break; fi
done
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>DroidSync</string>
  <key>CFBundleIdentifier</key><string>local.droidsync</string>
  <key>CFBundleName</key><string>DroidSync</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$(cat version.txt)</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --deep -s - "$APP"
echo "Built $(pwd)/$APP"
