import ApplicationServices
import Cocoa
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var accessibilityMenuItem: NSMenuItem!
    private var loginMenuItem: NSMenuItem!
    private var activationObserver: NSObjectProtocol?
    private var flagsMonitor: Any?
    private var permissionTimer: Timer?
    private let workQueue = DispatchQueue(label: "io.github.bettercmdtab.restore", qos: .userInteractive)

    private var wasCommandDown = false
    private var lastCommandReleaseTime: TimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()
        observeCommandKeyPassively()
        observeAppActivations()
        ensureAccessibility()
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

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            let symbol = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "BetterCmdTab")
            symbol?.isTemplate = true
            button.image = symbol
        }

        let menu = NSMenu()

        accessibilityMenuItem = NSMenuItem(
            title: "Accessibility: Checking…",
            action: #selector(openAccessibilitySettings),
            keyEquivalent: ""
        )
        accessibilityMenuItem.target = self
        menu.addItem(accessibilityMenuItem)

        menu.addItem(.separator())

        loginMenuItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginMenuItem.target = self
        menu.addItem(loginMenuItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit BetterCmdTab",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshMenuState()
    }

    private func ensureAccessibility() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary) {
            refreshMenuState()
            return
        }

        refreshMenuState()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            if AXIsProcessTrusted() {
                timer.invalidate()
                self.permissionTimer = nil
                self.refreshMenuState()
            }
        }
    }

    private func refreshMenuState() {
        if AXIsProcessTrusted() {
            accessibilityMenuItem.title = "Accessibility: Enabled"
            accessibilityMenuItem.isEnabled = false
        } else {
            accessibilityMenuItem.title = "Grant Accessibility Permission…"
            accessibilityMenuItem.isEnabled = true
        }

        if #available(macOS 13.0, *) {
            loginMenuItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        } else {
            loginMenuItem.isHidden = true
        }
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            // Ignored if app is not in /Applications or registration is denied.
        }
        refreshMenuState()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
