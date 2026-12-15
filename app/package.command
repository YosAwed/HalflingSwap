#!/bin/bash
# Package the existing build. Double-click in Finder or run ./package.command.
set -euo pipefail
cd "$(dirname "$0")"

APP="HalflingSwap.app"
OUTPUT="$(pwd)/../dist/HalflingSwap.dmg"
if [[ ! -x "$APP/Contents/MacOS/HalflingSwap" ]]; then
    echo "Build HalflingSwap.app with build.command first." >&2
    exit 1
fi

mkdir -p ../dist
WORK=$(mktemp -d "${TMPDIR:-/tmp}/halflingswap-dmg.XXXXXX")
MOUNT="$WORK/volume"
ATTACHED=false
cleanup() {
    if [[ "$ATTACHED" == true ]]; then
        hdiutil detach "$MOUNT" >/dev/null || return
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$WORK/staging" "$MOUNT"
ditto "$APP" "$WORK/staging/$APP"
ln -s /Applications "$WORK/staging/Applications"

hdiutil create -volname "HalflingSwap" -fs HFS+ -format UDRW \
    -srcfolder "$WORK/staging" "$WORK/writable.dmg"
hdiutil attach -readwrite -noverify -noautoopen \
    -mountpoint "$MOUNT" "$WORK/writable.dmg"
ATTACHED=true

# Store the install window's layout in the image's .DS_Store.
osascript - "$MOUNT" <<'APPLESCRIPT'
on run argv
    set volumeFolder to POSIX file (item 1 of argv) as alias
    tell application "Finder"
        set installFolder to folder (volumeFolder as text)
        open installFolder
        tell installFolder
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set bounds of container window to {200, 160, 800, 520}
            set viewOptions to icon view options of container window
            set arrangement of viewOptions to not arranged
            set icon size of viewOptions to 96
            set text size of viewOptions to 14
            set position of item "HalflingSwap.app" to {150, 140}
            set position of item "Applications" to {440, 140}
        end tell
        update installFolder without registering applications
        delay 2
        close container window of installFolder
    end tell
end run
APPLESCRIPT

sync
cp "$MOUNT/.DS_Store" "$WORK/staging/.DS_Store"
hdiutil detach "$MOUNT"
ATTACHED=false
# makehybrid supports the Finder auto-open flag on Apple Silicon as well.
hdiutil makehybrid -hfs -hfs-volume-name "HalflingSwap" \
    -hfs-openfolder "$WORK/staging" -o "$WORK/install.dmg" "$WORK/staging"
hdiutil convert "$WORK/install.dmg" -format UDZO \
    -imagekey zlib-level=9 -o "$WORK/HalflingSwap.dmg"
mv -f "$WORK/HalflingSwap.dmg" "$OUTPUT"
echo "Created: $OUTPUT"
