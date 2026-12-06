import ApplicationServices
import Cocoa
import Darwin

@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("GetProcessForPID")
@discardableResult
private func _GetProcessForPID(
    _ pid: pid_t,
    _ psn: UnsafeMutablePointer<ProcessSerialNumber>
) -> OSStatus

/// Restores an activated application's minimized window (including across Spaces and long-lived apps),
/// or reopens a window for windowless apps like Finder when switched to via Command+Tab.
enum WindowUnminimizer {
    private static let slpsUserGenerated: UInt32 = 0x200

    private typealias SLPSSetFrontFn = @convention(c) (
        UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32
    ) -> CGError

    private static let slpsSetFrontProcess: SLPSSetFrontFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let sym = dlsym(handle, "_SLPSSetFrontProcessWithOptions") else {
            return nil
        }
        return unsafeBitCast(sym, to: SLPSSetFrontFn.self)
    }()

    static func restoreIfNeeded(_ app: NSRunningApplication, allowReopenWindowless: Bool) {
        let pid = app.processIdentifier
        guard !hasOnScreenWindow(pid: pid) else { return }

        // 1. Fast path: un-minimize from standard AX window lists (current Space).
        if let wid = unminimizeFromAXWindows(pid: pid) {
            frontWindow(pid: pid, wid: wid)
            return
        }

        // 2. Cross-Space path: find off-screen normal windows ordered largest-first,
        // front the largest one to bring its Space into view, and retry AX un-minimize.
        let offScreenWids = candidateOffScreenWindowIDs(pid: pid)
        if let largestWid = offScreenWids.first {
            frontWindow(pid: pid, wid: largestWid)
            Thread.sleep(forTimeInterval: 0.08)
            if let wid = unminimizeFromAXWindows(pid: pid) {
                frontWindow(pid: pid, wid: wid)
                return
            }
            if let wid = unminimizeViaRemoteToken(pid: pid, targetWids: Set(offScreenWids)) {
                frontWindow(pid: pid, wid: wid)
                return
            }
        }

        // 3. Universal Dock-click reopen fallback: /usr/bin/open sends LaunchServices' native
        // reopen event even when the app is already active (works for long-lived apps like
        // Calendar, Spotify, and windowless Finder on Command+Tab).
        if !hasOnScreenWindow(pid: pid), (!offScreenWids.isEmpty || allowReopenWindowless),
           let bundlePath = app.bundleURL?.path {
            reopenViaLaunchServices(bundlePath: bundlePath)
        }
    }

    private static func reopenViaLaunchServices(bundlePath: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = [bundlePath]
        try? task.run()
    }

    private static func frontWindow(pid: pid_t, wid: CGWindowID) {
        var psn = ProcessSerialNumber()
        if _GetProcessForPID(pid, &psn) == noErr {
            _ = slpsSetFrontProcess?(&psn, wid, slpsUserGenerated)
        }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    private static func hasOnScreenWindow(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }

        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t, ownerPid == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat else {
                continue
            }
            if width > 50 && height > 50 {
                return true
            }
        }
        return false
    }

    /// Returns off-screen normal window IDs owned by `pid`, sorted by area descending.
    private static func candidateOffScreenWindowIDs(pid: pid_t) -> [CGWindowID] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var matches: [(wid: CGWindowID, area: CGFloat)] = []
        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t, ownerPid == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat else {
                continue
            }
            let onScreen = info[kCGWindowIsOnscreen as String] as? Bool ?? false
            if !onScreen && width > 100 && height > 100 {
                matches.append((wid, width * height))
            }
        }
        return matches.sorted { $0.area > $1.area }.map(\.wid)
    }

    private static func unminimizeFromAXWindows(pid: pid_t) -> CGWindowID? {
        let axApp = AXUIElementCreateApplication(pid)
        var candidates: [AXUIElement] = []

        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement] {
            candidates.append(contentsOf: windows)
        }

        for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &ref) == .success,
               let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                candidates.append(ref as! AXUIElement)
            }
        }

        for window in candidates where isMinimized(window) {
            restore(window)
            var wid: CGWindowID = 0
            _ = _AXUIElementGetWindow(window, &wid)
            return wid
        }
        return nil
    }

    private static func unminimizeViaRemoteToken(pid: pid_t, targetWids: Set<CGWindowID>) -> CGWindowID? {
        guard let token = CFDataCreateMutable(kCFAllocatorDefault, 20) else { return nil }
        CFDataSetLength(token, 20)
        guard let bytes = CFDataGetMutableBytePtr(token) else { return nil }
        memset(bytes, 0, 20)

        var pidField = pid
        memcpy(bytes, &pidField, 4)
        var magic: Int32 = 0x636f636f // "coco"
        memcpy(bytes + 8, &magic, 4)

        let deadline = CFAbsoluteTimeGetCurrent() + 0.15
        var elementID: UInt64 = 0

        while CFAbsoluteTimeGetCurrent() < deadline && elementID < 50_000 {
            memcpy(bytes + 12, &elementID, 8)
            elementID += 1

            guard let element = _AXUIElementCreateWithRemoteToken(token)?.takeRetainedValue() else {
                continue
            }

            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(element, &wid) == .success, targetWids.contains(wid) else {
                continue
            }

            var roleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
                  (roleRef as? String) == (kAXWindowRole as String) else {
                continue
            }

            if isMinimized(element) {
                restore(element)
                return wid
            }
        }
        return nil
    }

    private static func restore(_ window: AXUIElement) {
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    private static func isMinimized(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value)
        guard status == .success else { return false }
        if let boolVal = value as? Bool { return boolVal }
        if let numVal = value as? NSNumber { return numVal.boolValue }
        return false
    }
}
