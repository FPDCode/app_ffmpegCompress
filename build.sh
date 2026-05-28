#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="VideoCompressor"
DISPLAY_NAME="Video Compressor"
BUILD_DIR="build"
APP_BUNDLE="$BUILD_DIR/$DISPLAY_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

echo "Building $APP_NAME…"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS" "$RESOURCES"

swiftc \
    -O \
    -target arm64-apple-macos13 \
    -framework SwiftUI \
    -framework AppKit \
    -parse-as-library \
    -o "$MACOS/$APP_NAME" \
    VideoCompressor.swift

cp Info.plist "$CONTENTS/Info.plist"

# Strip any lingering extended attributes, then ad-hoc code sign.
xattr -cr "$APP_BUNDLE" 2>/dev/null || true
codesign --force --deep --sign - --options runtime --timestamp=none "$APP_BUNDLE" >/dev/null

# Verify the signature looks valid before we ship it.
codesign --verify --deep --strict "$APP_BUNDLE"

# Package with `ditto` (Apple's recommended way to zip .app bundles —
# preserves the resource fork / signature metadata that `zip` can drop).
ZIP_PATH="$BUILD_DIR/$APP_NAME.zip"
rm -f "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "Built: $APP_BUNDLE"
echo "Zipped: $ZIP_PATH"
echo "Launch with: open \"$APP_BUNDLE\""
