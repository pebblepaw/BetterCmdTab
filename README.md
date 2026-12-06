# BetterCmdTab v2

<p align="center">
  <img width="1600" alt="BetterCmdTab banner" src="docs/assets/bettercmdtab-banner.png" />
</p>

A small, headless macOS utility that restores a minimized window after you commit a switch with **Apple’s native Cmd+Tab**. No menu bar icon, Dock icon, replacement switcher, third-party dependencies, network code, telemetry, or collection of personal content.

Requires **macOS 12+** and Xcode Command Line Tools. Launch at Login uses Apple’s `SMAppService` on **macOS 13+**.

## Build and install

```bash
./build.sh              # Build and sign locally; does not install or launch
./test.sh               # Run isolated policy tests; does not launch the app
./build.sh --install    # Stop running instances, then replace the installed app
open /Applications/BetterCmdTab.app
```

The compiler uses `swiftc -swift-version 5 -O -warnings-as-errors`, targeting macOS 12 on the build machine’s architecture. No package manager or download is involved. The build defaults to an ad-hoc signature. To use your own signing identity:

```bash
CODESIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' ./build.sh
```

Signing disables network timestamps. This is a local source build, not a notarization/distribution workflow. Changing the signing identity or replacing an ad-hoc build can require granting Accessibility permission again.

`--install` stages and verifies the new bundle first, sends TERM to running BetterCmdTab instances belonging to your user, waits for exit, and only then replaces `/Applications/BetterCmdTab.app`. The app handles TERM through normal AppKit termination. Installation aborts if a process remains running, including one in another login session. A failed replacement attempts to restore the previous bundle. Installation never launches the app.

## Permissions and controls

Grant **Accessibility** in System Settings → Privacy & Security → Accessibility. A listen-only event tap may also require **Input Monitoring**, depending on macOS and its permission state. Permission/tap availability is checked every two seconds without repeatedly prompting. No Screen Recording permission is used.

Open BetterCmdTab again to see Accessibility and shortcut-observation status, toggle Launch at Login, or quit. Login-item errors are shown, and a registration awaiting approval opens Login Items settings. There is no persistent window, Dock icon, or menu bar item. Restoration pauses while the control dialog is open, while the session is inactive, or while the machine sleeps.

If the event tap is unavailable, **restoration pauses**. Ordinary app activations and Command releases are never used as substitute evidence of a Cmd+Tab gesture. Native Cmd+Tab continues to work unchanged.

## Architecture

All runtime code lives in `Sources/` and uses Apple frameworks only:

| File | Responsibility |
| --- | --- |
| `main.swift` | Headless lifecycle, permissions, workspace notifications, controls, clean shutdown |
| `UIStrings.swift` | Control-dialog copy |
| `InputObserver.swift` | Listen-only `CGEventTap`; always returns the original event |
| `SwitchIntent.swift` | Shortcut state and conservative windowless-reopen confirmation |
| `WindowInventory.swift` | In-memory AX window handles and observers, keyed by PID **and launch date** |
| `AXAccess.swift` | Typed, checked AX access; monotonic deadlines and thread-safe generations |
| `SwitchCoordinator.swift` | One cancellable restore transaction per committed switch |

1. **Observe the native gesture.** Command+Tab begins observation; repeated Tab/Shift+Tab and left/right arrow navigation stay within that gesture. Command release or Return commits. Escape, mouse input, unrelated keys/modifiers, or a lost tap cancels observation. Same-app re-selection works without requiring an app-activation notification. The callback only categorizes shortcut input and invalidates/schedules work; it makes no AX calls. It never changes, suppresses, posts, or reroutes an event.
2. **Maintain a window inventory.** Enumerate regular apps when monitoring starts and on launch/activation. AXObserver tracks window creation, focus/main changes, and destruction. Retain the last focused eligible standard/dialog window. Remove destroyed windows and terminated/replaced process identities. Coalesce notification bursts. Providers without notification support fall back to enumeration. Keep handles omitted by a later Space-limited list until destruction or an invalid-element result proves they are stale.
3. **Run one bounded transaction.** After a 120 ms activation-settlement interval, resolve the frontmost app, including the same-app case. Work runs on a serial AX queue. Each transaction has a monotonically increasing generation and a 1.6-second uptime deadline. Set a process-wide **50 ms AX messaging timeout on `AXUIElementCreateSystemWide()`** before enabling work. Every remote result is checked; failed reads remain unknown rather than becoming `false` or an empty list. Transient failures retry after 60 ms, within the original deadline.
4. **Restore and verify.** Prefer an existing non-minimized eligible window; otherwise restore the last focused minimized window, falling back to a known eligible window. Set minimized/main state as needed and use public AX raise. Success requires fresh reads showing `AXMinimized == false`, an unhidden/frontmost app, and that exact window as its AX focused window. A successful write or LaunchServices callback alone is not a successful transaction.
5. **Reopen only with evidence.** LaunchServices reopen requires a committed gesture and two successful, settled AX snapshots with no listed/cached/focused/main windows. An unknown read resets confirmation; a window observed earlier in the transaction permanently forbids reopening in that transaction. Desktop clicks cannot initiate reopen. Send at most one request, disable activation/recent-items/UI prompts, check the returned error and process identity, then verify a presented window.
6. **Cancel stale work.** New gestures, clicks/typing, app switches, termination, permission loss, sleep/session changes, and control-dialog use invalidate outstanding work. Check generation, app identity, frontmost app, permission, and deadline before and after every AX call. Scheduled retries and late LaunchServices callbacks cannot continue a cancelled transaction.

## Scope and limits

- This recognizes the standard native keyboard gesture; macOS exposes no public “Cmd+Tab committed” notification. Mouse selection inside the switcher and unusual/remapped shortcuts are deliberately ignored. The 120 ms settlement period is not a guarantee about an arbitrarily delayed native activation.
- AX reads can fail or providers can expose incomplete information. Such uncertainty results in a bounded failure or no action, not a blind reopen. “Windowless” means confirmed empty through the available public AX interface and retained inventory; undisclosed provider windows cannot be proven absent.
- Cached handles improve behavior across Spaces, but public AX raise/focus behavior still depends on the application and macOS. There is **no private SkyLight call, remote-token scan, or forced Space switch**. AX focus verification is not a pixel-level guarantee that macOS brought a window onto the current Space.
- Cancellation immediately invalidates future work. An AX message already in progress or a reopen event already submitted to LaunchServices cannot be retracted. Reopen requests do not request activation, and their late callbacks cannot trigger more work.
- No restoration runs when Accessibility or the listen-only tap is unavailable. The status dialog remains usable. Unsupported windows are left alone.

## Privacy and diagnostics

The app has **zero network code, telemetry, third-party libraries, content collection, or app-written log files**. It does not read window titles, document paths/URLs, text, screenshots, or key text. Only shortcut categories are inspected; no input history is retained. Process identity, AX handles, and the installed application URL needed for reopen exist transiently in memory. There is no database or custom preferences file.

Diagnostics use **Apple `os.Logger` only**, with subsystem `io.github.bettercmdtab`. Transaction outcomes contain only an ephemeral generation number, fixed outcome label, attempt count, elapsed milliseconds, and numeric AX status. They never include app names, bundle IDs/paths, PIDs, launch dates, window titles, input, or error descriptions. **macOS manages unified-log storage and retention**; the utility does not create log files itself.

```bash
log stream --style compact --predicate 'subsystem == "io.github.bettercmdtab"'
otool -L build/BetterCmdTab.app/Contents/MacOS/BetterCmdTab
```

Terminal outcomes include `restored`, `already_presented`, `reopened`, `cancelled`, `deadline`, `window_destroyed`, `no_eligible_window`, `ax_unknown_or_unsupported`, and reopen/target failures. A deadline is a failure to verify, never a claim of success.

## Validation

`./test.sh` exercises shortcut commits/cancellations, same-app intent, conservative empty-window confirmation, monotonic generation invalidation, pre/post-IPC cancellation, deadline guards, and AX-error propagation without starting the application or making live AX calls. `./build.sh` treats compiler warnings as errors and verifies the resulting code signature.

After installation, manually test the platform-dependent behavior:

- Minimize one/all windows, then Cmd+Tab to the app; repeat with several windows and verify the last focused eligible one is preferred.
- Select the current app again; test Shift+Tab, Escape cancellation, Return commit, and ordinary Command shortcuts.
- Rapidly switch away or click/type during a restore; verify no later focus theft.
- Close all Finder windows: Cmd+Tab should reopen one; a Desktop click should not.
- Test long-lived apps, multiple Spaces/full-screen Spaces, minimize animation, window destruction, and app quit/relaunch.
- Revoke/regrant permissions, test unavailable Input Monitoring, sleep/wake and session switching, reopen controls, toggle Launch at Login, and quit.

These interactive behaviors cannot be established by a compiler or isolated policy tests alone.

## License

[MIT](LICENSE)
