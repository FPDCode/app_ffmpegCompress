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

# Ad-hoc code sign so Gatekeeper/launch services are happy.
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null

echo "Built: $APP_BUNDLE"
echo "Launch with: open \"$APP_BUNDLE\""
