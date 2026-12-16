// User-priority input safety for foreground chains: event tagging, a pure arbiter that decides when the user has taken
// over, a listen-only session tap that feeds it, and ordered release of inputs mac-cu still holds down.
// The arbiter and the held-input tracker are pure so headless self-checks cover every branch without a live tap.
import CoreGraphics
import Foundation

/// Marks events mac-cu posts ("MACUEVNT"), so the tap can tell them apart from the user's own input.
let macCuEventTag: Int64 = 0x4D41_4355_4556_4E54

func makeMacCuEventSource() -> CGEventSource? {
    let source = CGEventSource(stateID: .privateState); source?.userData = macCuEventTag; return source
}
func tagMacCuEvent(_ event: CGEvent) { event.setIntegerValueField(.eventSourceUserData, value: macCuEventTag) }

// MARK: - Arbiter (pure)

/// How much pointer motion counts as the user taking control. Clicks, keys, scrolls and drags stop input in both.
enum PointerTolerance: String, CaseIterable {
    /// 3 motion events within 0.25 s, any distance.
    case standard
    /// For head pointers, joysticks and other drifting devices: 3 motion events within 0.5 s whose net travel (oldest to
    /// newest position in the window) is at least 48 pt, so jitter in place never stops a chain.
    case assistive
    var moveCount: Int { 3 }
    var moveWindow: TimeInterval { self == .assistive ? 0.5 : 0.25 }
    var minTravel: CGFloat { self == .assistive ? 48 : 0 }
}

/// The parts of one observed event the arbiter needs. Self-checks build these directly.
struct ObservedInput: Equatable {
    enum Kind: Equatable { case keyDown, keyUp, flagsChanged, mouseDown, mouseUp, mouseMoved, mouseDragged, scroll }
    var kind: Kind, time: TimeInterval, userData: Int64 = 0, keyCode: Int64? = nil, location: CGPoint? = nil, flags: UInt64? = nil
    var isMacCu: Bool { userData == macCuEventTag }

    /// Device-independent modifier bits (caps lock, shift, control, option, command, fn). Side and coalescing bits are
    /// dropped so a remapper's virtual keyboard reporting the same modifiers counts as the same state.
    static let modifierMask: UInt64 = [CGEventFlags.maskAlphaShift, .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
        .reduce(0) { $0 | $1.rawValue }

    static func kind(of type: CGEventType) -> Kind? {
        switch type {
        case .keyDown: return .keyDown
        case .keyUp: return .keyUp
        case .flagsChanged: return .flagsChanged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: return .mouseUp
        case .mouseMoved: return .mouseMoved
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return .mouseDragged
        case .scrollWheel: return .scroll
        default: return nil
        }
    }
    init(kind: Kind, time: TimeInterval, userData: Int64 = 0, keyCode: Int64? = nil, location: CGPoint? = nil, flags: UInt64? = nil) {
        (self.kind, self.time, self.userData, self.keyCode, self.location, self.flags) = (kind, time, userData, keyCode, location, flags)
    }
    init?(type: CGEventType, event: CGEvent, time: TimeInterval) {
        guard let kind = Self.kind(of: type) else { return nil }
        let key = kind == .keyDown || kind == .keyUp
        self.init(kind: kind, time: time, userData: event.getIntegerValueField(.eventSourceUserData),
                  keyCode: key ? event.getIntegerValueField(.keyboardEventKeycode) : nil,
                  location: key || kind == .flagsChanged ? nil : event.location,
                  flags: kind == .flagsChanged ? event.flags.rawValue & Self.modifierMask : nil)
    }
}

enum InputDecision: Equatable { case ignore, killswitch(String), userTakeover(String) }

/// Decides what the user's input means while mac-cu holds the foreground. Tagged mac-cu events are ignored; Esc twice
/// within `escapeWindow` is the kill switch; any other key, click, scroll, drag or real modifier change is a takeover;
/// pointer motion is a takeover once it passes the `PointerTolerance` rule. A `flagsChanged` event whose modifier state
/// equals the last known one is ignored: keyboard remappers post such untagged events when the front app changes.
struct InputArbiter {
    static let escapeKeyCode: Int64 = 53
    var tolerance: PointerTolerance { didSet { moves.removeAll() } }
    var escapeWindow: TimeInterval = 1.0
    private(set) var lastEscape: TimeInterval?, lastFlags: UInt64
    private var moves: [(time: TimeInterval, location: CGPoint?)] = []

    /// `flags` is the modifier state when observation starts, so a held caps lock is not mistaken for a change.
    init(tolerance: PointerTolerance = .standard, flags: UInt64 = 0) { self.tolerance = tolerance; lastFlags = flags & ObservedInput.modifierMask }

    mutating func reset(flags: UInt64 = 0) { lastEscape = nil; moves.removeAll(); lastFlags = flags & ObservedInput.modifierMask }

    mutating func observe(_ e: ObservedInput) -> InputDecision {
        if e.isMacCu { return .ignore }
        switch e.kind {
        case .keyUp, .mouseUp: return .ignore
        case .flagsChanged:
            guard let f = e.flags.map({ $0 & ObservedInput.modifierMask }) else { return .ignore }
            defer { lastFlags = f }
            return f == lastFlags ? .ignore : .userTakeover("Stopped: user changed a modifier key.")
        case .keyDown where e.keyCode == Self.escapeKeyCode:
            if let last = lastEscape, e.time >= last, e.time - last <= escapeWindow { lastEscape = nil; return .killswitch("Stopped: Esc pressed twice.") }
            lastEscape = e.time; return .userTakeover("Stopped: user pressed Esc.")
        case .keyDown: return .userTakeover("Stopped: user pressed a key.")
        case .mouseDown: return .userTakeover("Stopped: user clicked.")
        case .scroll: return .userTakeover("Stopped: user scrolled.")
        case .mouseDragged: return .userTakeover("Stopped: user dragged the pointer.")
        case .mouseMoved:
            moves = moves.filter { e.time >= $0.time && e.time - $0.time <= tolerance.moveWindow } + [(e.time, e.location)]
            guard moves.count >= tolerance.moveCount else { return .ignore }
            if tolerance.minTravel > 0, let a = moves.first?.location, let b = e.location, hypot(b.x - a.x, b.y - a.y) < tolerance.minTravel { return .ignore }
            moves.removeAll(); return .userTakeover("Stopped: user moved the pointer.")
        }
    }
}

// MARK: - Listen-only tap

/// Listen-only session tap on the main run loop that feeds an `InputArbiter`. It never alters or blocks events. When the
/// system refuses the tap (no Input Monitoring or Accessibility), `start()` returns false and `isActive` stays false, so
/// foreground chains keep working with the remaining focus checks. Start and stop on the main thread.
final class InputEventTap {
    static let eventMask: CGEventMask = ([.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseUp, .rightMouseUp, .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .scrollWheel] as [CGEventType]).reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }

    private(set) var arbiter: InputArbiter
    private(set) var failure: String?
    private var tap: CFMachPort?, source: CFRunLoopSource?
    private let onDecision: (InputDecision) -> Void
    var isActive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    init(tolerance: PointerTolerance = .standard, onDecision: @escaping (InputDecision) -> Void) {
        arbiter = InputArbiter(tolerance: tolerance, flags: CGEventSource.flagsState(.combinedSessionState).rawValue)
        self.onDecision = onDecision
    }

    @discardableResult func start() -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard tap == nil else { return true }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon { Unmanaged<InputEventTap>.fromOpaque(refcon).takeUnretainedValue().handle(type, event) }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: Self.eventMask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            failure = "The input tap is unavailable (grant Input Monitoring to stop on user input)."; return false
        }
        (tap, source, failure) = (port, src, nil)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes); CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        (tap, source) = (nil, nil)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let tap { CGEvent.tapEnable(tap: tap, enable: true) }; return }
        guard tap != nil, let input = ObservedInput(type: type, event: event, time: ProcessInfo.processInfo.systemUptime) else { return }
        let decision = arbiter.observe(input)
        if decision != .ignore { onDecision(decision) }
    }
}

// MARK: - Held inputs (pure)

enum InputDelivery: Equatable { case hid, pid(pid_t) }

/// One button or key mac-cu pressed and has not released yet.
struct HeldInput: Equatable {
    enum Control: Hashable { case mouse(button: Int64), key(code: Int64) }
    let control: Control, delivery: InputDelivery, location: CGPoint
    var isMouse: Bool { if case .mouse = control { return true }; return false }
}

/// Records presses in order and plans their release: mouse buttons first (newest first), then keys in reverse press
/// order, each through the delivery route that pressed it.
struct HeldInputTracker {
    private(set) var held: [HeldInput] = []
    var isEmpty: Bool { held.isEmpty }

    static func control(type: CGEventType, keyCode: Int64, button: Int64) -> (HeldInput.Control, down: Bool)? {
        switch type {
        case .leftMouseDown, .leftMouseUp: return (.mouse(button: 0), type == .leftMouseDown)
        case .rightMouseDown, .rightMouseUp: return (.mouse(button: 1), type == .rightMouseDown)
        case .otherMouseDown, .otherMouseUp: return (.mouse(button: button), type == .otherMouseDown)
        case .keyDown, .keyUp: return (.key(code: keyCode), type == .keyDown)
        default: return nil
        }
    }

    mutating func record(type: CGEventType, keyCode: Int64 = 0, button: Int64 = 0, location: CGPoint = .zero, delivery: InputDelivery) {
        guard let (control, down) = Self.control(type: type, keyCode: keyCode, button: button) else { return }
        if down {
            // A repeated press of a held control keeps its original place in the order.
            if !held.contains(where: { $0.control == control }) { held.append(HeldInput(control: control, delivery: delivery, location: location)) }
        } else {
            held.removeAll { $0.control == control }
        }
    }
    mutating func record(_ event: CGEvent, delivery: InputDelivery) {
        record(type: event.type, keyCode: event.getIntegerValueField(.keyboardEventKeycode),
               button: event.getIntegerValueField(.mouseEventButtonNumber), location: event.location, delivery: delivery)
    }

    var releasePlan: [HeldInput] { held.filter(\.isMouse).reversed() + held.filter { !$0.isMouse }.reversed() }
    mutating func drain() -> [HeldInput] { defer { held.removeAll() }; return releasePlan }

    /// Tagged release events for `plan`; mouse buttons release where the pointer is now.
    static func releaseEvents(for plan: [HeldInput], pointer: CGPoint?) -> [(CGEvent, InputDelivery)] {
        let source = makeMacCuEventSource()
        return plan.compactMap { input -> (CGEvent, InputDelivery)? in
            let event: CGEvent?
            switch input.control {
            case .key(let code): event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(truncatingIfNeeded: code), keyDown: false)
            case .mouse(let button):
                let type: CGEventType = button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp
                event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: pointer ?? input.location,
                                mouseButton: CGMouseButton(rawValue: UInt32(truncatingIfNeeded: button)) ?? .center)
            }
            guard let event else { return nil }
            if case .mouse(let button) = input.control { event.setIntegerValueField(.mouseEventButtonNumber, value: button) }
            event.flags = []; tagMacCuEvent(event); return (event, input.delivery)
        }
    }
}
