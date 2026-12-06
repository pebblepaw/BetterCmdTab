import Cocoa

final class InputObserver {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var intent = SwitchIntent()
    var onAction: ((SwitchIntent.Action) -> Void)?
    var available: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func start() {
        guard tap == nil else { return }
        let types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            if let context {
                Unmanaged<InputObserver>.fromOpaque(context).takeUnretainedValue().receive(type, event)
            }
            // Listen-only is enforced by WindowServer; always return the ORIGINAL event too.
            return Unmanaged.passUnretained(event)
        }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let createdTap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: callback, userInfo: userInfo
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: callback, userInfo: userInfo
        )
        guard let newTap = createdTap else {
            Diagnostics.log.notice("input state=unavailable")
            return
        }
        guard let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0) else {
            CFMachPortInvalidate(newTap)
            Diagnostics.log.error("input state=source_failed")
            return
        }
        tap = newTap
        source = newSource
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        Diagnostics.log.notice("input state=listening")
    }

    func stop() {
        onAction?(intent.observe(.lost, command: false))
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // A missed event makes the current gesture untrustworthy. Recreate on the health tick.
            stop()
            return
        }
        let input: SwitchIntent.Input
        switch type {
        case .flagsChanged: input = .flags
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: input = .mouse
        case .keyDown:
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 48: input = .tab
            case 123, 124: input = .navigation
            case 53: input = .escape
            case 36, 76: input = .enter
            default: input = .otherKey
            }
        default: return
        }
        let flags = event.flags
        let action = intent.observe(input, command: flags.contains(.maskCommand),
                                    incompatibleModifiers: !flags.intersection([.maskAlternate, .maskControl]).isEmpty)
        if action != .none { onAction?(action) }
    }
}
