#!/bin/bash
# Removes the macOS download-quarantine flag from Video Compressor.app
# so it can launch. Required because the app is ad-hoc signed (no Apple
# Developer ID / notarization).

set -e

APP_NAMES=(
    "/Applications/Video Compressor.app"
    "$HOME/Downloads/Video Compressor.app"
    "$(dirname "$0")/Video Compressor.app"
)

found=0
for app in "${APP_NAMES[@]}"; do
    if [ -d "$app" ]; then
        echo "Unblocking: $app"
        xattr -cr "$app" 2>/dev/null || true
        codesign --force --deep --sign - "$app" >/dev/null 2>&1 || true
        found=1
    fi
done

if [ "$found" -eq 0 ]; then
    echo "Video Compressor.app not found in /Applications, ~/Downloads, or this folder."
    echo "Move the app to /Applications first, then run this again."
    read -n 1 -s -r -p "Press any key to close…"
    exit 1
fi

echo
echo "Done. You can now double-click Video Compressor.app to open it."
read -n 1 -s -r -p "Press any key to close…"
