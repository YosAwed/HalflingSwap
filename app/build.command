#!/bin/bash
# Build HalflingSwap.app with swiftc (Xcode Command Line Tools suffice).
# Double-click in Finder, or run from Terminal: ./build.command
set -e
cd "$(dirname "$0")"

APP="HalflingSwap.app"
BIN="HalflingSwap"

echo "Compiling ${BIN}..."
swiftc -O -framework AppKit HalflingSwap.swift -o "${BIN}"

rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
mv "${BIN}" "${APP}/Contents/MacOS/${BIN}"
cp ../sys/boot.bin ../sys/halfling.bin ../sys/LICENSE "${APP}/Contents/Resources/"
printf 'APPL????' > "${APP}/Contents/PkgInfo"

cat > "${APP}/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>HalflingSwap</string>
    <key>CFBundleDisplayName</key>
    <string>HalflingSwap</string>
    <key>CFBundleIdentifier</key>
    <string>local.halfling-swap</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>HalflingSwap</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>X68000 Disk Image</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>xdf</string>
                <string>XDF</string>
            </array>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
        </dict>
    </array>
</dict>
</plist>
PLIST

# Ad-hoc signature so the locally built app launches without fuss.
codesign --force --sign - "${APP}" 2>/dev/null || true

echo ""
echo "Built: $(pwd)/${APP}"
echo "Drag it to /Applications if you like, then drop XDF files on it."
