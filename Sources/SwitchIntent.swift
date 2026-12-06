/// Only shortcut state is retained, never input text or a sequence of keys.
struct SwitchIntent {
    enum Input { case tab, navigation, escape, enter, otherKey, mouse, flags, lost }
    enum Action: Equatable { case none, began, committed, cancelled }
    private(set) var selecting = false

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
