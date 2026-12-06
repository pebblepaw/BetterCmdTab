import ApplicationServices
import Cocoa
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var activationObserver: NSObjectProtocol?
    private var flagsMonitor: Any?
    private let workQueue = DispatchQueue(label: "io.github.bettercmdtab.restore", qos: .userInteractive)

    private var wasCommandDown = false
    private var lastCommandReleaseTime: TimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate instances: if already running, exit silently (the running instance
        // handles reopen if the user launched it again to access controls).
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        if running.count > 1 {
            NSApplication.shared.terminate(nil)
            return
        }

        observeCommandKeyPassively()
        observeAppActivations()
        promptAccessibilityIfNeeded()
    }

    /// Re-launching BetterCmdTab while it's already running opens a minimal control dialog
    /// so you can check Accessibility, toggle Launch at Login, or quit without a menu bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControlDialog()
        return false
    }

    /// Passively observes Command key release so we can tell a Command+Tab switch apart from
    /// clicking the empty Desktop (which activates Finder without Command). Never intercepts keys.
    private func observeCommandKeyPassively() {
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return }
            let commandDown = event.modifierFlags.contains(.command)
            if self.wasCommandDown && !commandDown {
                self.lastCommandReleaseTime = ProcessInfo.processInfo.systemUptime
            }
            self.wasCommandDown = commandDown
        }
    }

    private func observeAppActivations() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  AXIsProcessTrusted(),
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                return
            }

            let now = ProcessInfo.processInfo.systemUptime
            let recentlyUsedCommand = self.wasCommandDown || (now - self.lastCommandReleaseTime) < 0.6
            let allowReopenWindowless = recentlyUsedCommand && NSEvent.pressedMouseButtons == 0

            // Brief delay lets macOS finish activating the app before checking on-screen windows.
            self.workQueue.asyncAfter(deadline: .now() + 0.06) {
                guard !app.isTerminated, app.isActive else { return }
                WindowUnminimizer.restoreIfNeeded(app, allowReopenWindowless: allowReopenWindowless)
            }
        }
    }

    private func promptAccessibilityIfNeeded() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    }

    private func showControlDialog() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        let alert = NSAlert()
        alert.messageText = "BetterCmdTab is running"
        let axStatus = AXIsProcessTrusted() ? "Enabled" : "Not granted (enable in Privacy & Security → Accessibility)"
        var loginStatus = ""
        var loginEnabled = false
        if #available(macOS 13.0, *) {
            loginEnabled = (SMAppService.mainApp.status == .enabled)
            loginStatus = "\nLaunch at Login: \(loginEnabled ? "On" : "Off")"
        }
        alert.informativeText = "Accessibility: \(axStatus)\(loginStatus)"

        alert.addButton(withTitle: "OK")
        if #available(macOS 13.0, *) {
            alert.addButton(withTitle: loginEnabled ? "Disable Launch at Login" : "Enable Launch at Login")
        }
        alert.addButton(withTitle: "Quit BetterCmdTab")

        let response = alert.runModal()
        if #available(macOS 13.0, *) {
            if response == .alertSecondButtonReturn {
                try? loginEnabled ? SMAppService.mainApp.unregister() : SMAppService.mainApp.register()
            } else if response == .alertThirdButtonReturn {
                NSApplication.shared.terminate(nil)
            }
        } else if response == .alertSecondButtonReturn {
            NSApplication.shared.terminate(nil)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
