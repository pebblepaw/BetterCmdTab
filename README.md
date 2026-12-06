# BetterCmdTab

<p align="center">
  <img width="1600" alt="BetterCmdTab banner" src="docs/assets/bettercmdtab-banner.png" />
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-12%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 12+" />
  <img src="https://img.shields.io/badge/Swift-Zero%20Dependencies-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift Zero Dependencies" />
  <img src="https://img.shields.io/badge/Telemetry-Zero-22c55e?style=flat-square" alt="Zero Telemetry" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="License: MIT" /></a>
</p>

A tiny, completely invisible macOS background utility that keeps **Apple's native `⌘+Tab` switcher** untouched and automatically un-minimizes minimized windows when you switch to them.

<p align="center">
  <img src="docs/assets/demo.gif" width="900" alt="BetterCmdTab Demo" />
</p>

## What you get

- **100% native macOS `⌘+Tab` UI** — no custom overlay, no key interception, and no disabling system hotkeys.
- **Automatic un-minimize** — when you `⌘+Tab` to an app whose windows are minimized, BetterCmdTab restores its window immediately.
- **Works across Spaces** — restores minimized windows even when you switch from an empty Desktop or another Space, and brings you straight to it.
- **Finder & windowless apps** — `⌘+Tab` to Finder with no open windows automatically reopens a Finder window (while clicking the empty Desktop leaves Finder alone).
- **Completely invisible** — runs silently in the background with no Dock icon and no menu bar icon.
- **Zero network code, zero telemetry, zero dependencies** — ~300 lines of plain Swift linking only to Apple system frameworks (`Cocoa`, `ApplicationServices`, `ServiceManagement`).
- **No Screen Recording permission required** — only asks for Accessibility permission.

## Build & install from source

Requires **macOS 12+** and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/pebblepaw/BetterCmdTab.git
cd BetterCmdTab
chmod +x build.sh
./build.sh --install
open /Applications/BetterCmdTab.app
```

On first launch, grant **Accessibility** permission in **System Settings → Privacy & Security → Accessibility** (called *Device Control and Data Access* on newer macOS). BetterCmdTab detects the permission automatically — no restart needed.

BetterCmdTab runs silently in the background with no Dock or menu bar icon. To check Accessibility status, toggle **Launch at Login**, or quit, simply open `BetterCmdTab` again from Spotlight or `/Applications`.

## How it works

Everything lives in two small Swift files under `Sources/`:

- `Sources/main.swift` — Background lifecycle (no menu bar or Dock icon), passive `⌘` modifier monitor, `NSWorkspace.didActivateApplicationNotification` observer, and reopen dialog for Launch at Login / Quit.
- `Sources/WindowUnminimizer.swift` — Checks whether the newly activated app has any visible on-screen window via `CGWindowListCopyWindowInfo`; if not, un-minimizes its minimized window via `AXUIElement` (including cross-Space lookup via remote AX tokens), fronts the restored window, or sends a standard LaunchServices reopen when switching to a windowless app via `⌘+Tab`.

## Privacy

BetterCmdTab contains **no networking code** (`URLSession`, `CFNetwork`, `Network`, or any third-party SDK) and **no auto-updater**. You can verify the compiled binary's linked frameworks directly:

```bash
otool -L /Applications/BetterCmdTab.app/Contents/MacOS/BetterCmdTab
```

## License

[MIT](LICENSE)
