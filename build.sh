#!/bin/sh
# Builds a universal (Apple silicon + Intel) NaruDrop.app and NaruDrop-<version>.dmg next to this script.
set -e
cd "$(dirname "$0")"
VERSION=$(cat version.txt)
swift build -c release --arch arm64 --arch x86_64
BINDIR=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
BIN=$BINDIR/NaruDrop

APP=NaruDrop.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/"
# UI text: Korean by default, English for English-language Macs.
cp -R Localization/*.lproj "$APP/Contents/Resources/"
# The app and Finder share extension use the same icon built from docs/brand/icon.png.
cp Assets/AppIcon.icns "$APP/Contents/Resources/"
# adb is not bundled: the app finds a Homebrew or Android SDK adb, or downloads Google's platform-tools itself.
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
  <key>CFBundleLocalizations</key><array><string>ko</string><string>en</string></array>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>NaruDrop</string>
  <key>CFBundleIdentifier</key><string>app.limodrop</string>
  <key>CFBundleName</key><string>NaruDrop</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <!-- Live Activities in the menu bar (macOS 27.3+); older macOS ignores this key. -->
  <key>NSSupportsLiveActivities</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>NaruDrop finds and connects to phones with Wireless debugging on your Wi-Fi.</string>
  <!-- Files from the Share extension or the Dock icon; rank None so NaruDrop never becomes anyone's default app. -->
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>File</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>None</string>
    <key>LSItemContentTypes</key><array><string>public.item</string><string>public.folder</string></array>
  </dict></array>
</dict></plist>
EOF

# Finder's Share menu: an app extension that hands the files to NaruDrop. Extensions must be sandboxed.
EXT="$APP/Contents/PlugIns/NaruDropShare.appex"
mkdir -p "$EXT/Contents/MacOS" "$EXT/Contents/Resources"
cp "$BINDIR/NaruDropShare" "$EXT/Contents/MacOS/"
cp Assets/AppIcon.icns "$EXT/Contents/Resources/"
cat > "$EXT/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
  <key>CFBundleDisplayName</key><string>NaruDrop</string>
  <key>CFBundleExecutable</key><string>NaruDropShare</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>app.limodrop.share</string>
  <key>CFBundleName</key><string>NaruDrop</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSExtension</key><dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.share-services</string>
    <key>NSExtensionPrincipalClass</key><string>ShareViewController</string>
    <key>NSExtensionAttributes</key><dict>
      <key>NSExtensionActivationRule</key>
      <string>SUBQUERY(extensionItems, \$item, SUBQUERY(\$item.attachments, \$a, ANY \$a.registeredTypeIdentifiers UTI-CONFORMS-TO "public.file-url").@count &gt; 0).@count &gt; 0</string>
    </dict>
  </dict>
</dict></plist>
EOF
cat > "$BINDIR/share.entitlements" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>
EOF

# Live Activities: a WidgetKit extension that draws them in the menu bar. It asks for macOS 27.3, so older
# macOS never loads it (the app falls back to notifications there; see LiveStatus.swift).
LIVE="$APP/Contents/PlugIns/NaruDropLive.appex"
mkdir -p "$LIVE/Contents/MacOS"
cp "$BINDIR/NaruDropLive" "$LIVE/Contents/MacOS/"
cat > "$LIVE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>ko</string>
  <key>CFBundleDisplayName</key><string>NaruDrop</string>
  <key>CFBundleExecutable</key><string>NaruDropLive</string>
  <key>CFBundleIdentifier</key><string>app.limodrop.live</string>
  <key>CFBundleName</key><string>NaruDropLive</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>27.3</string>
  <key>NSExtension</key><dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
  </dict>
</dict></plist>
EOF

# Record the SDK it was built with. SwiftPM's swiftbuild (Xcode 27) writes the deployment target (14.0) there
# instead, and macOS then draws the app the macOS 14 way: no Liquid Glass, old-style toolbar. Before signing.
SDK=$(xcrun --sdk macosx --show-sdk-version)
for b in "$APP/Contents/MacOS/NaruDrop" "$EXT/Contents/MacOS/NaruDropShare" "$LIVE/Contents/MacOS/NaruDropLive"; do
  xcrun vtool -set-build-version macos 14.0 "$SDK" -replace -output "$b" "$b" 2>/dev/null
done

# Inside out, and no --deep: that would re-sign the extensions without their sandbox entitlement.
codesign --force -s - --entitlements "$BINDIR/share.entitlements" "$EXT"
codesign --force -s - --entitlements "$BINDIR/share.entitlements" "$LIVE"
codesign --force -s - "$APP"

# DMG: the app plus an Applications shortcut to drag it onto.
DMG="NaruDrop-$VERSION.dmg"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
# LimoDrop (the old name) updates itself only from a "LimoDrop.app" in the DMG; this hidden link stands in for it.
ln -s "$APP" "$STAGE/LimoDrop.app"
rm -f "$DMG"
# The hidden flag on a link is lost by -srcfolder, so set it on a writable image, then compress that.
RW="$STAGE.rw.dmg"
MNT=$(mktemp -d)
hdiutil create -volname "NaruDrop $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$RW" >/dev/null
hdiutil attach -nobrowse -noautoopen -mountpoint "$MNT" "$RW" >/dev/null
chflags -h hidden "$MNT/LimoDrop.app"
hdiutil detach "$MNT" >/dev/null
hdiutil convert "$RW" -format UDZO -o "$DMG" >/dev/null
rm -f "$RW"
rmdir "$MNT"
rm -rf "$STAGE"
echo "Built $(pwd)/$APP and $(pwd)/$DMG"
