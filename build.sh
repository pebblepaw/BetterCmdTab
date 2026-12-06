#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"

if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--install" ) ]]; then
    echo "Usage: ./build.sh [--install]" >&2
    exit 2
fi

APP_NAME="BetterCmdTab"
APP_BUNDLE="build/${APP_NAME}.app"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
mkdir -p build/module-cache
BUILD_STAGE="$(mktemp -d build/.BetterCmdTab-build.XXXXXX)"
trap 'rm -rf -- "$BUILD_STAGE"' EXIT
STAGED_BUNDLE="${BUILD_STAGE}/${APP_NAME}.app"
CONTENTS_DIR="${STAGED_BUNDLE}/Contents"
mkdir -p "${CONTENTS_DIR}/MacOS"

# Explicit deployment target keeps the binary consistent with Info.plist.
echo "Compiling ${APP_NAME}..."
swiftc -target "$(uname -m)-apple-macosx12.0" \
    -swift-version 5 -O -warnings-as-errors \
    -module-cache-path build/module-cache \
    -framework Cocoa -framework ApplicationServices -framework ServiceManagement \
    Sources/*.swift -o "${CONTENTS_DIR}/MacOS/${APP_NAME}"
cp Info.plist "${CONTENTS_DIR}/Info.plist"

# Signing identity may be a Developer ID identity or '-' (the default ad-hoc signature).
# No timestamp service is contacted; the entire build works offline.
echo "Signing ${APP_BUNDLE}..."
codesign --force --sign "${CODESIGN_IDENTITY}" --timestamp=none "${STAGED_BUNDLE}"
codesign --verify --strict "${STAGED_BUNDLE}"
rm -rf -- "$APP_BUNDLE"
mv -- "$STAGED_BUNDLE" "$APP_BUNDLE"
rmdir -- "$BUILD_STAGE"
trap - EXIT
echo "Built ${APP_BUNDLE}"

if [[ "${1:-}" == "--install" ]]; then
    # Stage first so a copy failure does not remove the installed application.
    INSTALL_STAGE="$(mktemp -d /Applications/.BetterCmdTab-install.XXXXXX)"
    DESTINATION="/Applications/${APP_NAME}.app"
    INSTALL_COMMITTED=false
    cleanup_install() {
        local status=$?
        trap - EXIT HUP INT TERM
        if [[ "$INSTALL_COMMITTED" != true && ( -e "${INSTALL_STAGE}/previous.app" || -L "${INSTALL_STAGE}/previous.app" ) ]]; then
            if [[ ! -e "$DESTINATION" && ! -L "$DESTINATION" ]]; then
                if ! mv -- "${INSTALL_STAGE}/previous.app" "$DESTINATION"; then
                    echo "Rollback failed; previous app retained at ${INSTALL_STAGE}/previous.app" >&2
                    return "$status"
                fi
            else
                # Interrupted between replacement and commit: retain both copies for recovery.
                echo "Installation interrupted; backup retained at ${INSTALL_STAGE}/previous.app" >&2
                return "$status"
            fi
        fi
        rm -rf -- "$INSTALL_STAGE"
        return "$status"
    }
    trap cleanup_install EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    ditto "${APP_BUNDLE}" "${INSTALL_STAGE}/${APP_NAME}.app"
    codesign --verify --strict "${INSTALL_STAGE}/${APP_NAME}.app"

    # Stop all instances belonging to this user, then confirm exit before replacing anything.
    if pgrep -u "$(id -u)" -x "$APP_NAME" >/dev/null; then
        echo "Stopping ${APP_NAME}..."
        pkill -TERM -u "$(id -u)" -x "$APP_NAME" || {
            if pgrep -u "$(id -u)" -x "$APP_NAME" >/dev/null; then
                echo "Could not stop ${APP_NAME}; installation cancelled." >&2
                exit 1
            fi
        }
    fi
    for ((attempt = 0; attempt < 100; attempt++)); do
        if ! pgrep -x "$APP_NAME" >/dev/null; then break; fi
        sleep 0.1
    done
    if pgrep -x "$APP_NAME" >/dev/null; then
        echo "${APP_NAME} is still running (possibly in another login session); installation cancelled." >&2
        exit 1
    fi
    if [[ -e "$DESTINATION" || -L "$DESTINATION" ]]; then
        mv -- "$DESTINATION" "${INSTALL_STAGE}/previous.app"
    fi
    if ! mv -- "${INSTALL_STAGE}/${APP_NAME}.app" "$DESTINATION"; then
        exit 1
    fi
    INSTALL_COMMITTED=true
    echo "Installed to ${DESTINATION} (not launched)"
fi
