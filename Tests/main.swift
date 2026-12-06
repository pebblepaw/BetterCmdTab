import Foundation
import ApplicationServices

var assertions = 0
func expect(_ condition: @autoclosure () -> Bool, _ description: String) {
    assertions += 1
    guard condition() else { fatalError(description) }
}

// These tests are a separate executable: they never start NSApplication, install a tap,
// enumerate another application's windows, or mutate any Accessibility object.
var intent = SwitchIntent()
expect(intent.observe(.flags, command: true) == .cancelled, "Command alone must not start a switch")
expect(intent.observe(.flags, command: false) == .none, "Command release alone must not commit")
expect(intent.observe(.tab, command: true) == .began, "Cmd+Tab begins observation")
expect(intent.observe(.tab, command: true) == .none, "Repeated tabs belong to one gesture")
expect(intent.observe(.navigation, command: true) == .none, "Native left/right navigation preserves the gesture")
expect(intent.observe(.flags, command: true) == .none, "Shift changes while Command is held do not commit")
expect(intent.observe(.flags, command: false) == .committed, "Command release commits")
expect(intent.observe(.flags, command: false) == .none, "A gesture commits only once")
// The recognizer deliberately does not require an activation notification: same-app selection works.
expect(intent.observe(.tab, command: true) == .began, "Same-app selection starts normally")
expect(intent.observe(.enter, command: true) == .committed, "Return commits native selection")
expect(intent.observe(.flags, command: false) == .none, "Return plus Command-up must not double commit")

for cancellation in [SwitchIntent.Input.escape, .mouse, .otherKey, .lost] {
    expect(intent.observe(.tab, command: true) == .began, "Fresh gesture starts")
    expect(intent.observe(cancellation, command: true) == .cancelled, "Cancellation invalidates gesture")
    expect(intent.observe(.flags, command: false) == .none, "Cancelled gesture cannot later commit")
}
expect(intent.observe(.tab, command: true, incompatibleModifiers: true) == .cancelled, "Other shortcuts are not Cmd+Tab")
expect(intent.observe(.flags, command: false) == .none, "Other shortcut release cannot commit")
expect(intent.observe(.tab, command: false) == .cancelled, "Ordinary Tab does not imply switching")
expect(intent.observe(.mouse, command: false) == .cancelled, "Desktop click invalidates pending work")
expect(intent.observe(.navigation, command: true) == .cancelled, "An arrow alone cannot begin a switch")

var proof = ReopenGate()
expect(!proof.observe(.empty, now: 10), "One empty read is insufficient")
expect(!proof.observe(.empty, now: 10.05), "Empty reads must span the settlement interval")
expect(!proof.observe(.unknown, now: 10.1), "Unknown is not empty")
expect(!proof.observe(.empty, now: 10.2), "Unknown resets the confirmation interval")
expect(proof.observe(.empty, now: 10.4), "Two settled successful empty reads permit reopening")
expect(!proof.observe(.windowsPresent, now: 10.5), "Any known window forbids reopen")
expect(!proof.observe(.empty, now: 11), "Destruction during a transaction must not trigger reopen")
expect(!proof.observe(.empty, now: 12), "Known windows forbid reopen for the rest of the transaction")

let generation = Generation()
let first = generation.advance()
expect(generation.matches(first), "New generation is live")
let second = generation.advance()
expect(second > first && !generation.matches(first), "Replacement invalidates old work monotonically")

func expectFailure(_ action: () throws -> Void, matches: (AXFailure) -> Bool, _ description: String) {
    do { try action(); fatalError(description) }
    catch let failure as AXFailure { expect(matches(failure), description) }
    catch { fatalError("Unexpected error type") }
}
var calls = 0
let stale = AXAccess(deadline: AXAccess.now + 1, isCurrent: { generation.matches(first) })
expectFailure({ try stale.result { calls += 1; return .success } }, matches: {
    if case .cancelled = $0 { return true }; return false
}, "Stale transactions must not issue AX messages")
expect(calls == 0, "No side effect was issued for stale generation")
let expired = AXAccess(deadline: AXAccess.now - 1)
expectFailure({ try expired.result { calls += 1; return .success } }, matches: {
    if case .deadline = $0 { return true }; return false
}, "Expired transactions must not issue AX messages")
expect(calls == 0, "No side effect was issued past the deadline")
let current = AXAccess(deadline: AXAccess.now + 1, isCurrent: { generation.matches(second) })
expectFailure({ try current.result { _ = generation.advance(); return .success } }, matches: {
    if case .cancelled = $0 { return true }; return false
}, "A successful IPC completion after cancellation must not be treated as success")
let available = AXAccess(deadline: AXAccess.now + 1)
for error in [AXError.cannotComplete, .attributeUnsupported, .invalidUIElement, .noValue] {
    expectFailure({ try available.result { error } }, matches: {
        if case .api(let actual) = $0 { return actual == error }; return false
    }, "Every AX error must preserve unknown/error status")
}
expect(AXFailure.api(.cannotComplete).retryable, "Minimize-animation messaging failures are retryable")
expect(!AXFailure.api(.attributeUnsupported).retryable, "Unsupported operations must not spin")
expect(!AXFailure.api(.invalidUIElement).retryable, "Destroyed targets must not spin")
expect(!AXFailure.malformed.retryable, "Unexpected response types are not success")

print("Passed \(assertions) assertions; no app launch or live AX operations.")
