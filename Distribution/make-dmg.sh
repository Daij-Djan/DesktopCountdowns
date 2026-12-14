#!/bin/bash
# Builds a drag-to-install DMG for an exported (notarized) DesktopCountdowns.app
#
# usage: Distribution/make-dmg.sh <path/to/DesktopCountdowns.app> [output dir]
# optional: SIGN_IDENTITY="Developer ID Application: ..." to sign the dmg,
#           NOTARY_PROFILE=<notarytool keychain profile> to notarize + staple it
set -euo pipefail

APP="${1:?usage: $0 <path/to/App.app> [output dir]}"
APP="${APP%/}"
OUT_DIR="${2:-$(dirname "$APP")}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

APP_NAME="$(basename "$APP" .app)"
VERSION="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)"
BUILD="$(defaults read "$APP/Contents/Info.plist" CFBundleVersion)"
VOL_NAME="$APP_NAME $VERSION"
DMG="$OUT_DIR/$APP_NAME-$VERSION-$BUILD.dmg"

# window geometry, keep in sync with make_dmg_background.py
WIN_W=640
WIN_H=400
ICON_SIZE=128
APP_X=170
APPS_X=470
ICON_Y=180
# Finder window bounds include the title bar
TITLE_BAR_H=28

WORK="$(mktemp -d)"
MOUNT=""
trap '[ -n "$MOUNT" ] && hdiutil detach "$MOUNT" -quiet 2>/dev/null || true; rm -rf "$WORK"' EXIT

echo "› rendering background"
python3 "$SCRIPT_DIR/make_dmg_background.py" "$WORK"
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" -out "$WORK/background.tiff" >/dev/null

echo "› staging"
STAGE="$WORK/stage"
mkdir -p "$STAGE/.background"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
cp "$WORK/background.tiff" "$STAGE/.background/background.tiff"

echo "› creating writable image"
hdiutil create -quiet -volname "$VOL_NAME" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$WORK/rw.dmg"
# Finder only stores the background alias for volumes mounted under /Volumes,
# so mount normally (not via -mountpoint into a temp dir)
if [ -d "/Volumes/$VOL_NAME" ]; then
  echo "error: /Volumes/$VOL_NAME already exists, eject it first" >&2
  exit 1
fi
MOUNT="$(hdiutil attach -readwrite -noverify -noautoopen "$WORK/rw.dmg" | awk -F'\t' '/\/Volumes\//{print $NF}' | tail -1)"
[ -d "$MOUNT" ] || { echo "error: could not mount writable image" >&2; exit 1; }

echo "› laying out Finder window"
layout_window() {
osascript <<EOF
tell application "Finder"
  set dmgFolder to disk "$(basename "$MOUNT")"
  open dmgFolder
  set theWindow to container window of dmgFolder
  set current view of theWindow to icon view
  set toolbar visible of theWindow to false
  set statusbar visible of theWindow to false
  set the bounds of theWindow to {200, 120, 200 + $WIN_W, 120 + $WIN_H + $TITLE_BAR_H}
  set opts to the icon view options of theWindow
  set arrangement of opts to not arranged
  set icon size of opts to $ICON_SIZE
  set text size of opts to 13
  set background picture of opts to file ".background:background.tiff" of dmgFolder
  set position of item "$APP_NAME.app" of dmgFolder to {$APP_X, $ICON_Y}
  set position of item "Applications" of dmgFolder to {$APPS_X, $ICON_Y}
  update dmgFolder without registering applications
  delay 2
  close theWindow
end tell
EOF
}
has_background() {
  [ -f "$MOUNT/.DS_Store" ] && grep -q backgroundImageAlias "$MOUNT/.DS_Store"
}
# Finder sometimes silently drops the background (e.g. right after the mount),
# so give it a moment, then verify the alias made it into .DS_Store and retry if not
sleep 2
for attempt in 1 2 3 4 5; do
  layout_window
  sleep 3
  has_background && break
  echo "  background not stored yet, retrying ($attempt)"
done
has_background || { echo "error: Finder did not store the background picture" >&2; exit 1; }
# Finder rewrites .DS_Store without the background when the volume is ejected,
# so keep the good copy and restore it later on a mount Finder doesn't see
cp "$MOUNT/.DS_Store" "$WORK/DS_Store"

# use the app icon as the volume icon
if ICON_FILE="$(defaults read "$APP/Contents/Info.plist" CFBundleIconFile 2>/dev/null)"; then
  ICON_FILE="${ICON_FILE%.icns}.icns"
  if [ -f "$APP/Contents/Resources/$ICON_FILE" ]; then
    cp "$APP/Contents/Resources/$ICON_FILE" "$MOUNT/.VolumeIcon.icns"
    SetFile -a C "$MOUNT" 2>/dev/null || true
  fi
fi

chmod -Rf go-w "$MOUNT" || true
sync
hdiutil detach -quiet "$MOUNT"
MOUNT=""

echo "› restoring Finder layout"
MOUNT="$WORK/mount"
mkdir -p "$MOUNT"
hdiutil attach -quiet -readwrite -noverify -noautoopen -nobrowse -mountpoint "$MOUNT" "$WORK/rw.dmg"
cp "$WORK/DS_Store" "$MOUNT/.DS_Store"
has_background || { echo "error: could not restore the background picture" >&2; exit 1; }
sync
hdiutil detach -quiet "$MOUNT"
MOUNT=""

echo "› compressing"
mkdir -p "$OUT_DIR"
hdiutil convert -quiet "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG"

if [ -n "${SIGN_IDENTITY:-}" ]; then
  echo "› signing"
  codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"
fi
if [ -n "${NOTARY_PROFILE:-}" ]; then
  echo "› notarizing"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi

echo "✓ $DMG"
