#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
mkdir -p build/module-cache
swiftc -target "$(uname -m)-apple-macosx12.0" -swift-version 5 -O -warnings-as-errors \
    -module-cache-path build/module-cache \
    Sources/AXAccess.swift Sources/SwitchIntent.swift Tests/main.swift \
    -framework Cocoa -framework ApplicationServices -o build/PolicyTests
build/PolicyTests
