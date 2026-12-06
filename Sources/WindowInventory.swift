import Cocoa
import ApplicationServices

/// Owned exclusively by the AX queue. Observer callbacks only enqueue work onto that queue.
final class WindowInventory {
    final class Entry {
        let identity: AppIdentity
        let application: AXUIElement
        var windows: [AXUIElement] = []
        var lastFocused: AXUIElement?
        var observer: AXObserver?
        var observerUnsupported = false
        var subscriptions: [(AXUIElement, String)] = []

        init(_ identity: AppIdentity) {
            self.identity = identity
            application = AXUIElementCreateApplication(identity.pid)
        }
    }

    struct Snapshot {
        let listed: [AXUIElement]
        let focused: AXUIElement?
        let main: AXUIElement?
    }

    private let queue: DispatchQueue
    private var entries: [AppIdentity: Entry] = [:]
    private var pendingRefresh: Set<AppIdentity> = []

    init(queue: DispatchQueue) { self.queue = queue }

    func entry(for app: NSRunningApplication, access: AXAccess) throws -> Entry {
        try access.check()
        guard let identity = AppIdentity(app) else { throw AXFailure.cancelled }
        for old in Array(entries.keys) where old.pid == identity.pid && old != identity { remove(old) }
        if let entry = entries[identity] { return entry }
        let entry = Entry(identity)
        entries[identity] = entry
        return entry
    }

    func refresh(_ entry: Entry, access: AXAccess) throws -> Snapshot {
        try attachObserver(entry, access: access)
        let listed = try access.windows(entry.application)
        // Some providers enumerate only the current Space. Only destruction / invalidUIElement
        // removes cached windows; omission from a successful list alone is not proof of death.
        for window in listed { try remember(window, in: entry, access: access) }
        let focused = try access.window(entry.application, kAXFocusedWindowAttribute)
        let main = try access.window(entry.application, kAXMainWindowAttribute)
        for window in [focused, main].compactMap({ $0 }) { try remember(window, in: entry, access: access) }
        if let focused, try access.eligible(focused), try !access.bool(focused, kAXMinimizedAttribute) {
            entry.lastFocused = focused
        }
        return Snapshot(listed: listed, focused: focused, main: main)
    }

    func forget(_ window: AXUIElement, in entry: Entry) {
        entry.windows.removeAll { CFEqual($0, window) }
        if let last = entry.lastFocused, CFEqual(last, window) { entry.lastFocused = nil }
        if let observer = entry.observer {
            for (element, name) in entry.subscriptions where CFEqual(element, window) {
                let error = AXObserverRemoveNotification(observer, element, name as CFString)
                switch error {
                case .success, .invalidUIElement, .notificationNotRegistered: break
                default: Diagnostics.log.debug("observer operation=remove ax=\(error.rawValue, privacy: .public)")
                }
            }
        }
        entry.subscriptions.removeAll { CFEqual($0.0, window) }
    }

    func remove(_ identity: AppIdentity) {
        pendingRefresh.remove(identity)
        guard let entry = entries.removeValue(forKey: identity) else { return }
        if let observer = entry.observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        // Releasing AXObserver unregisters all of its notifications.
    }

    func removeTerminated(pid: pid_t, launchDate: Date?) {
        let live = NSRunningApplication(processIdentifier: pid).flatMap(AppIdentity.init)
        for identity in Array(entries.keys) where identity.pid == pid {
            // A delayed terminate notification must never evict a replacement using the same PID.
            if let launchDate {
                if identity.launchDate == launchDate { remove(identity) }
            } else if identity != live { remove(identity) }
        }
    }

    func reset() {
        for identity in Array(entries.keys) { remove(identity) }
    }

    private func remember(_ window: AXUIElement, in entry: Entry, access: AXAccess) throws {
        if !entry.windows.contains(where: { CFEqual($0, window) }) { entry.windows.append(window) }
        try subscribe(window, kAXUIElementDestroyedNotification, entry: entry, access: access)
    }

    private func attachObserver(_ entry: Entry, access: AXAccess) throws {
        if entry.observer == nil && !entry.observerUnsupported {
            var observer: AXObserver?
            do {
                try access.result {
                    AXObserverCreate(entry.identity.pid, { observer, element, name, context in
                        guard let context else { return }
                        let inventory = Unmanaged<WindowInventory>.fromOpaque(context).takeUnretainedValue()
                        inventory.queue.async { [weak inventory] in
                            inventory?.receive(observer, element: element, name: name as String)
                        }
                    }, &observer)
                }
                guard let observer else { throw AXFailure.malformed }
                entry.observer = observer
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            } catch AXFailure.api(let error) where error == .notImplemented || error == .notificationUnsupported {
                entry.observerUnsupported = true
                Diagnostics.log.notice("observer state=unsupported ax=\(error.rawValue, privacy: .public)")
            }
        }
        for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification] {
            try subscribe(entry.application, name, entry: entry, access: access)
        }
    }

    private func subscribe(_ element: AXUIElement, _ name: String, entry: Entry, access: AXAccess) throws {
        guard let observer = entry.observer,
              !entry.subscriptions.contains(where: { CFEqual($0.0, element) && $0.1 == name }) else { return }
        do {
            try access.result {
                AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            }
        } catch AXFailure.api(let error) where error == .notificationUnsupported || error == .notificationAlreadyRegistered {
            // Unsupported notifications fall back to launch/activation/transaction enumeration.
            if error == .notificationUnsupported {
                Diagnostics.log.debug("observer operation=subscribe ax=\(error.rawValue, privacy: .public)")
            }
        }
        entry.subscriptions.append((element, name))
    }

    private func receive(_ observer: AXObserver, element: AXUIElement, name: String) {
        guard let entry = entries.values.first(where: { $0.observer.map { CFEqual($0, observer) } ?? false }) else { return }
        if name == kAXUIElementDestroyedNotification {
            forget(element, in: entry)
            return
        }
        guard AXIsProcessTrusted(), let app = NSRunningApplication(processIdentifier: entry.identity.pid),
              AppIdentity(app) == entry.identity else {
            remove(entry.identity)
            return
        }
        if name == kAXWindowCreatedNotification && !entry.windows.contains(where: { CFEqual($0, element) }) {
            entry.windows.append(element)
        }
        // Coalesce a burst of AX events; a busy provider must not build a queue of full enumerations.
        guard pendingRefresh.insert(entry.identity).inserted else { return }
        queue.asyncAfter(deadline: .now() + 0.03) { [weak self, weak entry] in
            guard let self, let entry, self.entries[entry.identity] === entry else { return }
            self.pendingRefresh.remove(entry.identity)
            do {
                let access = AXAccess(deadline: AXAccess.now + 0.25)
                _ = try self.refresh(entry, access: access)
                for window in entry.windows {
                    try self.subscribe(window, kAXUIElementDestroyedNotification, entry: entry, access: access)
                }
            } catch let error as AXFailure {
                Diagnostics.log.debug("inventory operation=notification ax=\(error.code, privacy: .public)")
            } catch {
                Diagnostics.log.error("inventory state=unexpected_failure")
            }
        }
    }
}
