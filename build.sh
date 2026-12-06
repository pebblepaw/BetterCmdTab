#!/usr/bin/env bash
set -euo pipefail

APP_NAME="BetterCmdTab"
BUILD_DIR="build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}"

echo "Compiling ${APP_NAME}..."
swiftc \
    -swift-version 5 \
    -O \
    -framework Cocoa \
    -framework ApplicationServices \
    -framework ServiceManagement \
    Sources/*.swift \
    -o "${MACOS_DIR}/${APP_NAME}"

cp Info.plist "${CONTENTS_DIR}/Info.plist"

echo "Signing ${APP_BUNDLE} (ad-hoc)..."
codesign --force --deep --sign - "${APP_BUNDLE}"

echo "Built ${APP_BUNDLE}"

if [[ "${1:-}" == "--install" ]]; then
    echo "Installing to /Applications/${APP_NAME}.app..."
    rm -rf "/Applications/${APP_NAME}.app"
    cp -R "${APP_BUNDLE}" "/Applications/${APP_NAME}.app"
    echo "Installed to /Applications/${APP_NAME}.app"
fi
