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
VENDOR_DIR="vendor"

# --- Vendored ffmpeg / ffprobe (static arm64 builds) -------------------------
# Cached in ./vendor/ across builds. Downloaded once, then reused.
FFMPEG_URL="https://www.osxexperts.net/ffmpeg711arm.zip"
FFPROBE_URL="https://www.osxexperts.net/ffprobe711arm.zip"

mkdir -p "$VENDOR_DIR"

download_binary() {
    local name="$1"
    local url="$2"
    local target="$VENDOR_DIR/$name"
    if [ -x "$target" ]; then
        return
    fi
    echo "Downloading $name (static arm64)…"
    local zip="$VENDOR_DIR/$name.zip"
    curl -sSL --fail "$url" -o "$zip"
    unzip -q -o "$zip" -d "$VENDOR_DIR"
    rm -f "$zip"
    chmod +x "$target"
}

download_binary ffmpeg  "$FFMPEG_URL"
download_binary ffprobe "$FFPROBE_URL"

echo "Building $APP_NAME…"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS" "$RESOURCES"

# Embed the vendored binaries inside the .app so end users don't need
# Homebrew or any other system install.
cp "$VENDOR_DIR/ffmpeg"  "$RESOURCES/ffmpeg"
cp "$VENDOR_DIR/ffprobe" "$RESOURCES/ffprobe"
chmod +x "$RESOURCES/ffmpeg" "$RESOURCES/ffprobe"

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
