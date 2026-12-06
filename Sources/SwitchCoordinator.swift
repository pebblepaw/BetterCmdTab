import Cocoa
import ApplicationServices

final class SwitchCoordinator {
    private final class Transaction {
        let id: UInt64
        let app: NSRunningApplication
        let identity: AppIdentity
        let started = AXAccess.now
        let deadline: TimeInterval
        var window: AXUIElement?
        var sawEligibleWindows = false
        var reopenGate = ReopenGate()
        var finderVisibilityGate = FinderVisibilityGate()
        var changed = false
        var raised = false
        var reopenSent = false
        var reopenCompleted = false
        var lastAX: Int32 = 0
        var attempts = 0

        init(id: UInt64, app: NSRunningApplication, identity: AppIdentity) {
            self.id = id
            self.app = app
            self.identity = identity
            deadline = started + 1.6
        }
    }

    private let queue = DispatchQueue(label: "io.github.bettercmdtab.ax", qos: .userInitiated)
    private let generation = Generation()
    private lazy var inventory = WindowInventory(queue: queue)
    private var transaction: Transaction? // AX queue only
    private var target: AppIdentity? // Main thread only
    private var pending: UInt64? // Main thread only
    private var enabled = false // Main thread only

    func setEnabled(_ newValue: Bool) {
        guard newValue != enabled else { return }
        enabled = newValue
        cancel()
        if newValue {
            warm(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular })
        } else {
            queue.async { self.inventory.reset() }
        }
    }

    func handle(_ action: SwitchIntent.Action) {
        switch action {
        case .began, .cancelled: cancel()
        case .committed:
            cancel()
            guard enabled else { return }
            let id = generation.advance()
            pending = id
            // Native activation can arrive just after Command-up. Re-read the frontmost app,
            // including the same-app case, once this short settlement period has elapsed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, self.generation.matches(id) else { return }
                self.pending = nil
                guard let app = NSWorkspace.shared.frontmostApplication,
                      app.activationPolicy == .regular,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      let identity = AppIdentity(app) else {
                    Diagnostics.log.notice("transaction id=\(id, privacy: .public) outcome=no_target")
                    return
                }
                self.target = identity
                let transaction = Transaction(id: id, app: app, identity: identity)
                self.queue.async {
                    self.transaction = transaction
                    self.step(transaction)
                }
            }
        case .none: break
        }
    }

    func activated(_ app: NSRunningApplication) {
        if let target, target != AppIdentity(app) { cancel() }
        enumerate(app)
    }

    func terminated(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        let date = app.launchDate
        if let target, target.pid == pid,
           date == target.launchDate || NSRunningApplication(processIdentifier: pid).flatMap(AppIdentity.init) != target {
            cancel()
        }
        queue.async { self.inventory.removeTerminated(pid: pid, launchDate: date) }
    }

    func cancel() {
        _ = generation.advance()
        target = nil
        if let pending {
            Diagnostics.log.notice("transaction id=\(pending, privacy: .public) outcome=cancelled")
            self.pending = nil
        }
        queue.async {
            if let transaction = self.transaction, !self.generation.matches(transaction.id) {
                self.finish(transaction, "cancelled")
            }
        }
    }

    func enumerate(_ app: NSRunningApplication, attempt: Int = 0) {
        guard enabled, app.activationPolicy == .regular else { return }
        queue.async {
            guard AXIsProcessTrusted(), !app.isTerminated else { return }
            do {
                let access = AXAccess(deadline: AXAccess.now + 0.25)
                let entry = try self.inventory.entry(for: app, access: access)
                _ = try self.inventory.refresh(entry, access: access)
            } catch let error as AXFailure {
                if error.retryable && attempt < 2 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        self.enumerate(app, attempt: attempt + 1)
                    }
                } else {
                    Diagnostics.log.debug("inventory operation=enumerate ax=\(error.code, privacy: .public)")
                }
            } catch {
                Diagnostics.log.error("inventory state=unexpected_failure")
            }
        }
    }

    private func warm(_ applications: [NSRunningApplication]) {
        guard enabled, let first = applications.first else { return }
        enumerate(first)
        // Yield between apps so initial inventory cannot monopolize the AX queue.
        queue.async {
            DispatchQueue.main.async { self.warm(Array(applications.dropFirst())) }
        }
    }

    private func access(for transaction: Transaction) -> AXAccess {
        AXAccess(deadline: transaction.deadline, isCurrent: { [generation] in
            generation.matches(transaction.id) && AXIsProcessTrusted() &&
                AppIdentity(transaction.app) == transaction.identity &&
                NSWorkspace.shared.frontmostApplication.flatMap(AppIdentity.init) == transaction.identity
        })
    }

    private func step(_ transaction: Transaction) {
        guard self.transaction === transaction else { return }
        transaction.attempts += 1
        let access = access(for: transaction)
        do {
            try access.check()
            if transaction.app.isHidden {
                transaction.app.unhide()
                transaction.changed = true
            }
            let entry = try inventory.entry(for: transaction.app, access: access)
            if transaction.reopenSent && !transaction.reopenCompleted {
                retry(transaction)
                return
            }
            if transaction.window == nil {
                let snapshot = try inventory.refresh(entry, access: access)
                var candidates: [(AXUIElement, Bool)] = []
                for window in entry.windows {
                    do {
                        if try access.eligible(window) {
                            candidates.append((window, try access.bool(window, kAXMinimizedAttribute)))
                        }
                    } catch AXFailure.api(.invalidUIElement) {
                        inventory.forget(window, in: entry)
                    }
                }
                if !candidates.isEmpty {
                    transaction.sawEligibleWindows = true
                    _ = transaction.reopenGate.observe(.windowsPresent, now: AXAccess.now)
                }
                let visible = candidates.filter { !$0.1 }.map { $0.0 }
                let minimized = candidates.filter { $0.1 }.map { $0.0 }
                let preferred = snapshot.focused ?? entry.lastFocused
                func choose(_ windows: [AXUIElement]) -> AXUIElement? {
                    if let preferred, let match = windows.first(where: { CFEqual($0, preferred) }) { return match }
                    if let last = entry.lastFocused, let match = windows.first(where: { CFEqual($0, last) }) { return match }
                    return windows.first
                }
                transaction.window = choose(visible) ?? choose(minimized)
                if transaction.window == nil {
                    guard !transaction.sawEligibleWindows else { finish(transaction, "no_eligible_window"); return }
                    if transaction.reopenSent { retry(transaction); return }
                    if transaction.reopenGate.observe(.empty, now: AXAccess.now) {
                        try reopen(transaction, access: access)
                    } else {
                        retry(transaction)
                    }
                    return
                }
            }
            guard let window = transaction.window else { throw AXFailure.malformed }
            let minimized = try access.bool(window, kAXMinimizedAttribute)
            if minimized {
                transaction.changed = true
                transaction.raised = false
                try access.set(window, kAXMinimizedAttribute, false)
                // Let the animation settle before read-back; never sleep on the event thread.
                retry(transaction)
                return
            }
            if !transaction.raised {
                do {
                    try access.set(window, kAXMainAttribute, true)
                } catch AXFailure.api(.attributeUnsupported) {
                    // Some providers expose main as read-only; raise + verified focus still works.
                    Diagnostics.log.debug("presentation state=main_unsupported")
                }
                try access.raise(window)
                if #available(macOS 14.0, *) {
                    transaction.app.activate()
                } else {
                    transaction.app.activate(options: [.activateIgnoringOtherApps])
                }
                transaction.raised = true
                // A successful mutation is not success until a subsequent read verifies presentation.
                retry(transaction)
                return
            }
            if try presented(window, in: entry, access: access) {
                let isFinder = transaction.app.bundleIdentifier == "com.apple.finder"
                if isFinder, !transaction.reopenSent,
                   let onScreen = hasOnScreenNormalWindow(pid: transaction.identity.pid), !onScreen {
                    if transaction.finderVisibilityGate.observe(onScreen: false, now: AXAccess.now) {
                        try reopen(transaction, access: access)
                    } else {
                        retry(transaction)
                    }
                    return
                }
                entry.lastFocused = window
                finish(transaction, transaction.reopenSent ? "reopened" : (transaction.changed ? "restored" : "already_presented"))
                return
            }
            retry(transaction)
        } catch let failure as AXFailure {
            _ = transaction.reopenGate.observe(.unknown, now: AXAccess.now)
            transaction.lastAX = failure.code
            switch failure {
            case .cancelled: finish(transaction, "cancelled")
            case .deadline: finish(transaction, "deadline")
            case .api(.invalidUIElement):
                // Do not issue another remote message to a destroyed target. Notification handling
                // or the next successful enumeration will prune it before any later transaction.
                finish(transaction, "window_destroyed")
            default:
                if failure.retryable { retry(transaction) }
                else { finish(transaction, "ax_unknown_or_unsupported") }
            }
        } catch {
            finish(transaction, "internal_failure")
        }
    }

    private func presented(_ window: AXUIElement, in entry: WindowInventory.Entry, access: AXAccess) throws -> Bool {
        guard try !access.bool(window, kAXMinimizedAttribute),
              try !access.bool(entry.application, kAXHiddenAttribute),
              try access.bool(entry.application, kAXFrontmostAttribute),
              let focused = try access.window(entry.application, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(focused, window)
    }

    private func hasOnScreenNormalWindow(pid: pid_t) -> Bool? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t, ownerPid == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat else {
                continue
            }
            let alpha = info[kCGWindowAlpha as String] as? CGFloat ?? 1
            if alpha > 0 && width > 50 && height > 50 {
                return true
            }
        }
        return false
    }

    private func reopen(_ transaction: Transaction, access: AXAccess) throws {
        try access.check()
        if transaction.app.bundleIdentifier == "com.apple.finder" {
            transaction.reopenSent = true
            transaction.window = nil
            transaction.raised = false
            let homeURL = FileManager.default.homeDirectoryForCurrentUser
            DispatchQueue.main.async {
                let opened = NSWorkspace.shared.open(homeURL)
                self.queue.async {
                    guard self.transaction === transaction else { return }
                    if opened {
                        transaction.reopenCompleted = true
                    } else {
                        self.finish(transaction, "reopen_failed")
                    }
                }
            }
            retry(transaction)
            return
        }
        guard let url = transaction.app.bundleURL, url.isFileURL else { finish(transaction, "reopen_unavailable"); return }
        transaction.reopenSent = true
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.promptsUserIfNeeded = false
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = false
        configuration.allowsRunningApplicationSubstitution = false
        try access.check()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
            self.queue.async {
                guard self.transaction === transaction else { return }
                do {
                    try self.access(for: transaction).check()
                    guard error == nil, app.flatMap(AppIdentity.init) == transaction.identity else {
                        self.finish(transaction, "reopen_failed")
                        return
                    }
                    transaction.reopenCompleted = true
                    // The outstanding retry verifies that the reopen produced a presented window.
                } catch AXFailure.cancelled {
                    self.finish(transaction, "cancelled")
                } catch {
                    self.finish(transaction, "deadline")
                }
            }
        }
        retry(transaction)
    }

    private func retry(_ transaction: Transaction) {
        queue.asyncAfter(deadline: .now() + 0.06) { self.step(transaction) }
    }

    private func finish(_ transaction: Transaction, _ outcome: String) {
        guard self.transaction === transaction else { return }
        self.transaction = nil
        let elapsed = Int((AXAccess.now - transaction.started) * 1_000)
        Diagnostics.log.notice("transaction id=\(transaction.id, privacy: .public) outcome=\(outcome, privacy: .public) attempts=\(transaction.attempts, privacy: .public) elapsed_ms=\(elapsed, privacy: .public) ax=\(transaction.lastAX, privacy: .public)")
    }
}
