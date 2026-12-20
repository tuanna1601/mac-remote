import AppKit
import DesktopCore

final class RemoteInput {
    let authorized: () -> Bool
    private let deliver: (CGEvent) -> Void

    init(authorized: @escaping () -> Bool = CGPreflightPostEventAccess,
         deliver: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) {
        self.authorized = authorized
        self.deliver = deliver
    }
    private var held = Set<Int>()
    private var buttons = Set<Int>()
    var hasHeldInput: Bool { !held.isEmpty || !buttons.isEmpty }
    private var position = CGPoint.zero
    private let source = CGEventSource(stateID: .privateState)
    private let downs: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    private let ups: [CGEventType] = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
    private let drags: [CGEventType] = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    private let modifiers: [Int: CGEventFlags] = [54: .maskCommand, 55: .maskCommand, 56: .maskShift,
        60: .maskShift, 58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl,
        63: .maskSecondaryFn, 57: .maskAlphaShift]

    func post(_ input: Input, in bounds: CGRect) throws {
        guard input.valid, authorized() else { throw DesktopError.failed("Input permission unavailable.") }
        let flags = CGEventFlags(rawValue: input.flags).intersection(
            [.maskCommand, .maskControl, .maskShift, .maskAlternate, .maskSecondaryFn, .maskAlphaShift, .maskNumericPad])
        let code = input.code
        let event: CGEvent?
        switch input.kind {
        case .keyDown, .keyUp, .flags:
            let down: Bool
            if input.kind == .flags {
                guard let mask = modifiers[code] else { return }
                down = flags.contains(mask) && !held.contains(code)
            } else { down = input.kind == .keyDown }
            if !down && !held.contains(code) { return }
            event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
            if input.kind == .flags { event?.type = .flagsChanged }
            if down {
                if !held.insert(code).inserted { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            } else { held.remove(code) }
        case .scroll:
            position = input.point(in: bounds)
            event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: Int32(input.dy), wheel2: Int32(input.dx), wheel3: 0)
            event?.location = position
        case .move, .down, .up:
            position = input.point(in: bounds)
            let button = input.kind == .move ? buttons.min() ?? 0 : code
            let type: CGEventType
            if input.kind == .down {
                guard buttons.insert(button).inserted else { return }
                type = downs[button]
            } else if input.kind == .up {
                guard buttons.remove(button) != nil else { return }
                type = ups[button]
            } else { type = buttons.isEmpty ? .mouseMoved : drags[button] }
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position,
                            mouseButton: CGMouseButton(rawValue: UInt32(button))!)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(input.clicks))
        }
        guard let event else { throw DesktopError.failed("Unable to create remote input event.") }
        event.flags = flags
        deliver(event)
    }

    func releaseAll() {
        for code in held {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false)
            if modifiers[code] != nil { event?.type = .flagsChanged }
            event?.flags = []
            if let event { deliver(event) }
        }
        for button in buttons {
            let event = CGEvent(mouseEventSource: source, mouseType: ups[button], mouseCursorPosition: position,
                                mouseButton: CGMouseButton(rawValue: UInt32(button))!)
            event?.flags = []
            if let event { deliver(event) }
        }
        held.removeAll()
        buttons.removeAll()
    }
}
