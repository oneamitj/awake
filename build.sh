#!/bin/bash
# Builds Awake.app (menu bar keep-awake utility) with the Swift command line tools.
# Produces a universal binary (Apple silicon + Intel) plus release zip and dmg in build/.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${VERSION:-1.0}"
APP="build/Awake.app"
ZIP="build/Awake-${VERSION}.zip"

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

for ARCH in arm64 x86_64; do
  swiftc -O -swift-version 5 \
    -target "${ARCH}-apple-macos14.0" \
    -parse-as-library \
    -framework SwiftUI -framework IOKit \
    Sources/main.swift \
    -o "build/obj/Awake-${ARCH}"
done
lipo -create build/obj/Awake-arm64 build/obj/Awake-x86_64 -output "$APP/Contents/MacOS/Awake"
rm -rf build/obj

# App icon: render 1024px master, scale into an iconset, pack as .icns.
ICONSET="build/AppIcon.iconset"
mkdir -p "$ICONSET"
swift Tools/make_icon.swift build/icon_1024.png
for S in 16 32 128 256 512; do
  sips -z $S $S build/icon_1024.png --out "$ICONSET/icon_${S}x${S}.png" >/dev/null
  sips -z $((S*2)) $((S*2)) build/icon_1024.png --out "$ICONSET/icon_${S}x${S}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET" build/icon_1024.png

# macOS 26 icon (Assets.car from Icon/AppIcon.icon). Without it, macOS 26's Dark and
# Tinted icon styles repaint the legacy .icns (e.g. black tile). The dark variant keeps
# the coffee fill. Needs Xcode 26's actool; skipped if Xcode is missing (the .icns
# above still works everywhere, just without a custom dark variant).
XCODE_DEV="${XCODE_DEV:-/Applications/Xcode.app/Contents/Developer}"
if DEVELOPER_DIR="$XCODE_DEV" xcrun --find actool >/dev/null 2>&1; then
  rm -rf build/AppIcon.icon build/actool
  cp -R Icon/AppIcon.icon build/AppIcon.icon
  mkdir -p build/AppIcon.icon/Assets build/actool
  swift Tools/make_icon.swift build/AppIcon.icon/Assets/cup.png --layer
  DEVELOPER_DIR="$XCODE_DEV" xcrun actool "$PWD/build/AppIcon.icon" --compile "$PWD/build/actool" \
    --platform macosx --minimum-deployment-target 14.0 --app-icon AppIcon \
    --output-partial-info-plist "$PWD/build/actool/partial.plist" >/dev/null
  cp build/actool/Assets.car "$APP/Contents/Resources/Assets.car"
  rm -rf build/AppIcon.icon build/actool
  ICON_NAME_KEY="<key>CFBundleIconName</key><string>AppIcon</string>"
else
  echo "warning: Xcode actool not found; skipping macOS 26 icon (dark style will show a black tile)." >&2
  ICON_NAME_KEY=""
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Awake</string>
  <key>CFBundleDisplayName</key><string>Awake</string>
  <key>CFBundleIdentifier</key><string>local.awake.menubar</string>
  <key>CFBundleExecutable</key><string>Awake</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  ${ICON_NAME_KEY}
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" >/dev/null
ditto -c -k --keepParent "$APP" "$ZIP"

# Disk image: app + Applications shortcut, with a styled Finder window
# (latte background, arrow, big icons). Styling is done by Finder via AppleScript;
# set NO_DMG_STYLE=1 to skip it (plain window), e.g. on CI.
DMG="build/Awake-${VERSION}.dmg"
RW="build/Awake-rw.dmg"
STAGE="build/dmg"
VOL="Awake"
mkdir -p "$STAGE/.background"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
swift Tools/make_dmg_background.swift build/bg.png 1 >/dev/null
swift Tools/make_dmg_background.swift build/bg@2x.png 2 >/dev/null
tiffutil -cathidpicheck build/bg.png build/bg@2x.png -out "$STAGE/.background/background.tiff" 2>/dev/null

if [ -d "/Volumes/$VOL" ]; then
  echo "A volume named '$VOL' is mounted. Eject it and rerun." >&2
  exit 1
fi

hdiutil create -quiet -volname "$VOL" -srcfolder "$STAGE" -fs HFS+ -format UDRW -size 20m -ov "$RW"
MOUNT_DEV=$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | awk '/Apple_HFS/ {print $1}')

if [ "${NO_DMG_STYLE:-0}" != "1" ]; then
  if ! osascript <<APPLESCRIPT
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 860, 568}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 128
    set text size of opts to 13
    set background picture of opts to file ".background:background.tiff"
    set position of item "Awake.app" of container window to {165, 215}
    set position of item "Applications" of container window to {495, 215}
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
  then
    echo "warning: Finder styling failed (allow Terminal to control Finder?); DMG will be plain." >&2
  fi
fi

# Volume icon goes in after Finder: Finder drops .VolumeIcon.icns while styling.
cp "$APP/Contents/Resources/AppIcon.icns" "/Volumes/$VOL/.VolumeIcon.icns"
SetFile -a C "/Volumes/$VOL" 2>/dev/null || true

sync
hdiutil detach -quiet "$MOUNT_DEV" || hdiutil detach -quiet -force "$MOUNT_DEV"
hdiutil convert -quiet "$RW" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG"
rm -rf "$STAGE" "$RW" build/bg.png build/bg@2x.png

echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/Awake"))"
echo "Release zip: $ZIP"
echo "Release dmg: $DMG"
