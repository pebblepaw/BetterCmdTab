import ApplicationServices
import Cocoa
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let input = InputObserver()
    private let coordinator = SwitchCoordinator()
    private var observers: [NSObjectProtocol] = []
    private var healthTimer: Timer?
    private var terminationSignal: DispatchSourceSignal?
    private var timeoutReady = false
    private var suspended = false
    private var sessionInactive = false
    private var showingControls = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.bettercmdtab")
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownDate = NSRunningApplication.current.launchDate ?? .distantFuture
        if duplicates.contains(where: {
            guard $0.processIdentifier != ownPID else { return false }
            let date = $0.launchDate ?? .distantFuture
            return date < ownDate || (date == ownDate && $0.processIdentifier < ownPID)
        }) {
            NSApp.terminate(nil)
            return
        }
        // Passing the SYSTEM-WIDE object sets the default for every AX message in this process.
        let error = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.05)
        timeoutReady = error == .success
        if !timeoutReady { Diagnostics.log.error("startup state=timeout_failed ax=\(error.rawValue, privacy: .public)") }
        input.onAction = { [weak self] in self?.coordinator.handle($0) }
        observeWorkspace()
        // --install requests TERM. Let AppKit perform normal shutdown before replacement.
        signal(SIGTERM, SIG_IGN)
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signalSource.setEventHandler { NSApp.terminate(nil) }
        signalSource.resume()
        terminationSignal = signalSource
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let trusted = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        Diagnostics.log.notice("accessibility enabled=\(trusted, privacy: .public)")
        updateHealth()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.updateHealth() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        input.stop()
        coordinator.setEnabled(false)
        healthTimer?.invalidate()
        terminationSignal?.cancel()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControls()
        return false
    }

    private func updateHealth() {
        let ready = timeoutReady && AXIsProcessTrusted() && !suspended && !sessionInactive && !showingControls
        if ready {
            if !input.available { input.stop(); input.start() }
        } else if input.available {
            input.stop()
        }
        coordinator.setEnabled(ready && input.available)
    }

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                switch note.name {
                case NSWorkspace.didActivateApplicationNotification: self.coordinator.activated(app)
                case NSWorkspace.didTerminateApplicationNotification: self.coordinator.terminated(app)
                default: self.coordinator.enumerate(app)
                }
            })
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                switch note.name {
                case NSWorkspace.willSleepNotification: self.suspended = true
                case NSWorkspace.didWakeNotification: self.suspended = false
                case NSWorkspace.sessionDidResignActiveNotification: self.sessionInactive = true
                default: self.sessionInactive = false
                }
                self.coordinator.cancel()
                self.updateHealth()
            })
        }
    }

    private func showControls() {
        guard !showingControls else { return }
        let wasListening = input.available
        showingControls = true
        updateHealth()
        defer { showingControls = false; updateHealth() }
        if #available(macOS 14.0, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }

        let alert = NSAlert()
        alert.messageText = UIStrings.title
        var status = AXIsProcessTrusted() ? UIStrings.accessibilityEnabled : UIStrings.accessibilityMissing
        status += wasListening ? UIStrings.inputEnabled : UIStrings.inputUnavailable
        status += timeoutReady ? "" : UIStrings.timeoutFailed
        status += "\nLast switch: \(coordinator.lastOutcomeSummary)"
        status += UIStrings.observationHelp
        var loginRegistered = false
        if #available(macOS 13.0, *) {
            switch SMAppService.mainApp.status {
            case .enabled: status += UIStrings.loginEnabled; loginRegistered = true
            case .requiresApproval: status += UIStrings.loginApproval; loginRegistered = true
            case .notRegistered: status += UIStrings.loginDisabled
            case .notFound: status += UIStrings.loginUnavailable
            @unknown default: status += UIStrings.loginUnavailable
            }
        } else { status += UIStrings.loginUnsupported }
        alert.informativeText = status
        alert.addButton(withTitle: UIStrings.ok)
        if #available(macOS 13.0, *) {
            alert.addButton(withTitle: loginRegistered ? UIStrings.disableLogin : UIStrings.enableLogin)
        }
        alert.addButton(withTitle: UIStrings.quit)
        let response = alert.runModal()
        if #available(macOS 13.0, *) {
            if response == .alertSecondButtonReturn {
                do {
                    if loginRegistered { try SMAppService.mainApp.unregister() }
                    else { try SMAppService.mainApp.register() }
                    if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
                } catch {
                    Diagnostics.log.error("login outcome=failed")
                    let failure = NSAlert()
                    failure.messageText = UIStrings.loginFailed
                    failure.informativeText = UIStrings.loginFailedHelp
                    failure.runModal()
                }
            } else if response == .alertThirdButtonReturn { NSApp.terminate(nil) }
        } else if response == .alertSecondButtonReturn { NSApp.terminate(nil) }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
