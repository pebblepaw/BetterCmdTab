/// Only shortcut state is retained, never input text or a sequence of keys.
struct SwitchIntent {
    enum Input { case tab, navigation, escape, enter, otherKey, mouse, flags, lost }
    enum Action: Equatable { case none, began, committed, cancelled }
    private(set) var selecting = false

    // A release may be absent from the tap even though its Cmd+Tab key-down arrived.
    // Reconciliation can finish an observed gesture, never invent one from activation.
    mutating func reconcile(command: Bool, incompatibleModifiers: Bool = false) -> Action {
        guard selecting else { return .none }
        return observe(.flags, command: command, incompatibleModifiers: incompatibleModifiers)
    }

    mutating func observe(_ input: Input, command: Bool, incompatibleModifiers: Bool = false) -> Action {
        if input == .lost || input == .mouse || input == .escape || incompatibleModifiers {
            selecting = false
            return .cancelled
        }
        if input == .tab && command {
            let beginning = !selecting
            selecting = true
            return beginning ? .began : .none
        }
        if input == .navigation && command && selecting { return .none }
        if selecting && ((input == .flags && !command) || input == .enter) {
            selecting = false
            return .committed
        }
        if input == .otherKey || input == .navigation || input == .enter || (input == .tab && !command) || (input == .flags && command && !selecting) {
            selecting = false
            return .cancelled
        }
        return .none
    }
}

/// Require settled, successful absence reads after trying to present an existing window.
/// Unlike ReopenGate, this permits Finder recovery when its windows remain on another Space.
struct FinderVisibilityGate {
    private var absentSince: Double?

    mutating func observe(onScreen: Bool?, now: Double) -> Bool {
        guard onScreen == false else { absentSince = nil; return false }
        if let absentSince { return now - absentSince >= 0.35 }
        absentSince = now
        return false
    }
}

/// A failed enumeration cannot prove emptiness, and a previously observed window cannot turn
/// into a reopen request just because that window was destroyed during the transaction.
struct ReopenGate {
    enum Evidence { case unknown, windowsPresent, empty }
    private var sawWindows = false
    private var emptySince: Double?

    mutating func observe(_ evidence: Evidence, now: Double) -> Bool {
        switch evidence {
        case .unknown:
            emptySince = nil
        case .windowsPresent:
            sawWindows = true
            emptySince = nil
        case .empty:
            guard !sawWindows else { return false }
            if let since = emptySince { return now - since >= 0.1 }
            emptySince = now
        }
        return false
    }
}
