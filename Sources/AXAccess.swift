import ApplicationServices
import Cocoa
import os

enum Diagnostics {
    static let log = Logger(subsystem: "io.github.bettercmdtab", category: "runtime")
}

struct AppIdentity: Hashable {
    let pid: pid_t
    let launchDate: Date

    init?(_ app: NSRunningApplication) {
        guard !app.isTerminated, let date = app.launchDate else { return nil }
        pid = app.processIdentifier
        launchDate = date
    }
}

/// The input thread invalidates work without waiting for an in-flight AX message.
final class Generation {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func advance() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        precondition(value < UInt64.max)
        value += 1
        return value
    }

    func matches(_ candidate: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value == candidate
    }
}

enum AXFailure: Error {
    case api(AXError), malformed, cancelled, deadline

    var retryable: Bool {
        if case .api(let error) = self {
            return error == .cannotComplete || error == .failure || error == .noValue
        }
        return false
    }

    var code: Int32 {
        if case .api(let error) = self { return error.rawValue }
        return 0
    }
}

/// A thrown read is UNKNOWN, never an empty window list or `false`.
/// Every remote operation is checked both before and after its bounded IPC.
struct AXAccess {
    let deadline: TimeInterval
    var isCurrent: () -> Bool = { true }

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func check() throws {
        guard isCurrent() else { throw AXFailure.cancelled }
        guard Self.now < deadline else { throw AXFailure.deadline }
    }

    func result(_ operation: () -> AXError) throws {
        try check()
        let error = operation()
        try check()
        guard error == .success else { throw AXFailure.api(error) }
    }

    func value(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef {
        var value: CFTypeRef?
        try result { AXUIElementCopyAttributeValue(element, attribute as CFString, &value) }
        guard let value else { throw AXFailure.malformed }
        return value
    }

    func bool(_ element: AXUIElement, _ attribute: String) throws -> Bool {
        let raw = try value(element, attribute)
        guard CFGetTypeID(raw) == CFBooleanGetTypeID(), let result = raw as? Bool else {
            throw AXFailure.malformed
        }
        return result
    }

    func string(_ element: AXUIElement, _ attribute: String) throws -> String {
        guard let result = try value(element, attribute) as? String else { throw AXFailure.malformed }
        return result
    }

    func window(_ element: AXUIElement, _ attribute: String) throws -> AXUIElement? {
        do {
            let raw = try value(element, attribute)
            guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw AXFailure.malformed }
            return (raw as! AXUIElement)
        } catch AXFailure.api(.noValue), AXFailure.api(.attributeUnsupported) {
            // Focus/main are optional supplements to AXWindows, not prerequisites for it.
            return nil
        }
    }

    func windows(_ element: AXUIElement) throws -> [AXUIElement] {
        let raw = try value(element, kAXWindowsAttribute)
        guard CFGetTypeID(raw) == CFArrayGetTypeID(), let array = raw as? [AnyObject],
              array.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else {
            throw AXFailure.malformed
        }
        return array.map { $0 as! AXUIElement }
    }

    func eligible(_ window: AXUIElement) throws -> Bool {
        do {
            guard try string(window, kAXRoleAttribute) == kAXWindowRole else { return false }
            let subrole = try string(window, kAXSubroleAttribute)
            return Self.eligible(role: kAXWindowRole, subrole: subrole)
        } catch AXFailure.api(.noValue), AXFailure.api(.attributeUnsupported) {
            return false
        }
    }

    static func eligible(role: String, subrole: String) -> Bool {
        // Finder's Desktop is not a standard/dialog window. Never inspect its title,
        // children, or content, and never let it prevent windowless recovery.
        role == kAXWindowRole && (subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole)
    }

    func set(_ element: AXUIElement, _ attribute: String, _ value: Bool) throws {
        try result {
            AXUIElementSetAttributeValue(element, attribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
        }
    }

    func raise(_ element: AXUIElement) throws {
        try result { AXUIElementPerformAction(element, kAXRaiseAction as CFString) }
    }
}
