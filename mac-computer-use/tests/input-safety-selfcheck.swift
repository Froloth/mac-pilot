// Headless checks for InputSafety.swift and KeyboardLayout.swift: the user-takeover arbiter, held-input release order
// and keyboard layout lookup. No event tap is created, no event is posted and no window opens.
// swiftc -parse-as-library InputSafety.swift KeyboardLayout.swift input-safety-selfcheck.swift
import CoreGraphics
import Foundation

@main struct InputSafetySelfcheck {
    static var failures = 0, checks = 0

    static func check(_ ok: Bool, _ label: String, line: UInt = #line) {
        checks += 1
        if !ok { failures += 1; print("FAIL \(label) (line \(line))") }
    }
    static func takeover(_ d: InputDecision) -> Bool { if case .userTakeover = d { return true }; return false }
    static func input(_ kind: ObservedInput.Kind, _ t: TimeInterval, key: Int64? = nil, at p: CGPoint? = nil, flags: UInt64? = nil, ours: Bool = false) -> ObservedInput {
        ObservedInput(kind: kind, time: t, userData: ours ? macCuEventTag : 0, keyCode: key, location: p, flags: flags)
    }

    static func main() {
        arbiter()
        cgEventReduction()
        heldInputs()
        keyboardLayout()
        print("input-safety selfcheck: \(checks - failures)/\(checks) passed")
        if failures > 0 { exit(1) }
    }

    static func arbiter() {
        check(macCuEventTag != 0, "event tag is non-zero")
        check(makeMacCuEventSource()?.userData == macCuEventTag, "private event source carries the tag")

        // Tagged mac-cu events never count as the user.
        var a = InputArbiter()
        for kind: ObservedInput.Kind in [.keyDown, .mouseDown, .scroll, .mouseDragged, .flagsChanged] {
            check(a.observe(input(kind, 0, key: 0, flags: CGEventFlags.maskCommand.rawValue, ours: true)) == .ignore, "tagged \(kind) ignored")
        }
        for i in 0..<6 { check(a.observe(input(.mouseMoved, Double(i) * 0.01, at: CGPoint(x: i * 100, y: 0), ours: true)) == .ignore, "tagged move \(i) ignored") }
        check(a.observe(input(.keyDown, 0.1, key: 53, ours: true)) == .ignore && a.lastEscape == nil, "tagged Esc does not arm the kill switch")

        // Esc twice within 1 s is the kill switch; the first Esc is already a takeover.
        a = InputArbiter()
        check(takeover(a.observe(input(.keyDown, 10, key: 53))), "first Esc is a takeover")
        check(a.observe(input(.keyDown, 11, key: 53)) == .killswitch("Stopped: Esc pressed twice."), "Esc twice within 1.0 s (boundary) is the kill switch")
        check(a.lastEscape == nil, "kill switch disarms after firing")
        a = InputArbiter()
        _ = a.observe(input(.keyDown, 10, key: 53))
        check(a.observe(input(.keyDown, 10.4, key: 53)) == .killswitch("Stopped: Esc pressed twice."), "Esc twice 0.4 s apart is the kill switch")
        a = InputArbiter()
        _ = a.observe(input(.keyDown, 10, key: 53))
        let late = a.observe(input(.keyDown, 11.01, key: 53))
        check(takeover(late) && late != .killswitch("Stopped: Esc pressed twice."), "Esc twice 1.01 s apart is not the kill switch")
        check(a.lastEscape == 11.01, "a late Esc re-arms the kill switch")
        a = InputArbiter()
        _ = a.observe(input(.keyDown, 10, key: 53)); _ = a.observe(input(.keyDown, 10.2, key: 0))
        check(a.observe(input(.keyDown, 10.5, key: 53)) == .killswitch("Stopped: Esc pressed twice."), "another key between Escs keeps the window")

        // Every untagged key, click, scroll or drag is a takeover; ups are not.
        a = InputArbiter()
        check(a.observe(input(.keyDown, 1, key: 0)) == .userTakeover("Stopped: user pressed a key."), "untagged key is a takeover")
        check(a.observe(input(.mouseDown, 1, at: .zero)) == .userTakeover("Stopped: user clicked."), "untagged click is a takeover")
        check(a.observe(input(.scroll, 1, at: .zero)) == .userTakeover("Stopped: user scrolled."), "untagged scroll is a takeover")
        check(a.observe(input(.mouseDragged, 1, at: .zero)) == .userTakeover("Stopped: user dragged the pointer."), "untagged drag is a takeover")
        check(a.observe(input(.keyUp, 1, key: 0)) == .ignore && a.observe(input(.mouseUp, 1, at: .zero)) == .ignore, "key and mouse ups are ignored")
        let mapped: [(CGEventType, ObservedInput.Kind?)] = [(.keyDown, .keyDown), (.leftMouseDown, .mouseDown), (.rightMouseDown, .mouseDown),
            (.otherMouseDown, .mouseDown), (.scrollWheel, .scroll), (.leftMouseDragged, .mouseDragged), (.rightMouseDragged, .mouseDragged),
            (.mouseMoved, .mouseMoved), (.flagsChanged, .flagsChanged), (.tapDisabledByTimeout, nil), (.null, nil)]
        for (type, kind) in mapped { check(ObservedInput.kind(of: type) == kind, "event type \(type.rawValue) maps to \(String(describing: kind))") }
        check(InputEventTap.eventMask & (1 << CGEventType.scrollWheel.rawValue) != 0 && InputEventTap.eventMask & (1 << CGEventType.otherMouseDown.rawValue) != 0,
              "tap mask covers scroll and other buttons")

        // flagsChanged: a remapper repeating the current modifier state is ignored; a real change is a takeover.
        let caps = CGEventFlags.maskAlphaShift.rawValue, cmd = CGEventFlags.maskCommand.rawValue
        a = InputArbiter(flags: caps)
        check(a.observe(input(.flagsChanged, 1, flags: caps)) == .ignore, "no-op flagsChanged with caps lock held at start ignored")
        check(a.observe(input(.flagsChanged, 1, flags: caps | 0x2000_0000_0000)) == .ignore, "bits outside the modifier mask ignored")
        check(a.observe(input(.flagsChanged, 1, flags: caps | cmd)) == .userTakeover("Stopped: user changed a modifier key."), "command press is a takeover")
        check(a.observe(input(.flagsChanged, 1.1, flags: caps | cmd)) == .ignore, "repeated state after a change ignored")
        check(a.observe(input(.flagsChanged, 1.2, flags: nil)) == .ignore, "flagsChanged without flags ignored")

        // Pointer tolerance: standard needs 3 moves within 0.25 s at any distance.
        a = InputArbiter(tolerance: .standard)
        check(a.observe(input(.mouseMoved, 0, at: .zero)) == .ignore && a.observe(input(.mouseMoved, 0.1, at: .zero)) == .ignore, "two moves stay below standard")
        check(a.observe(input(.mouseMoved, 0.2, at: CGPoint(x: 1, y: 0))) == .userTakeover("Stopped: user moved the pointer."), "third move within 0.25 s is a takeover")
        a = InputArbiter(tolerance: .standard)
        for (i, t) in [0, 0.2, 0.4, 0.6, 0.8].enumerated() { check(a.observe(input(.mouseMoved, t, at: CGPoint(x: i, y: 0))) == .ignore, "slow standard move \(i) ignored") }
        a = InputArbiter(tolerance: .standard)
        _ = a.observe(input(.mouseMoved, 0)); _ = a.observe(input(.mouseMoved, 0.05))
        check(a.observe(input(.mouseMoved, 0.1)) == .userTakeover("Stopped: user moved the pointer."), "standard counts moves without locations")

        // Assistive needs 3 moves within 0.5 s and at least 48 pt of net travel.
        a = InputArbiter(tolerance: .assistive)
        for (i, t) in [0, 0.1, 0.2, 0.3, 0.4].enumerated() {
            check(a.observe(input(.mouseMoved, t, at: CGPoint(x: i % 2 == 0 ? 0 : 30, y: 0))) == .ignore, "assistive jitter \(i) in place ignored")
        }
        a = InputArbiter(tolerance: .assistive)
        _ = a.observe(input(.mouseMoved, 0, at: .zero)); _ = a.observe(input(.mouseMoved, 0.2, at: CGPoint(x: 30, y: 0)))
        check(a.observe(input(.mouseMoved, 0.4, at: CGPoint(x: 47, y: 0))) == .ignore, "assistive 47 pt stays below threshold")
        check(a.observe(input(.mouseMoved, 0.45, at: CGPoint(x: 30, y: 40))) == .userTakeover("Stopped: user moved the pointer."), "assistive 50 pt is a takeover")
        a = InputArbiter(tolerance: .assistive)
        _ = a.observe(input(.mouseMoved, 0, at: .zero)); _ = a.observe(input(.mouseMoved, 0.1, at: CGPoint(x: 100, y: 0)))
        check(a.observe(input(.mouseMoved, 0.2, at: CGPoint(x: 0, y: 0))) == .ignore, "assistive round trip with no net travel ignored")
        a = InputArbiter(tolerance: .assistive)
        _ = a.observe(input(.mouseMoved, 0, at: .zero)); _ = a.observe(input(.mouseMoved, 0.4, at: CGPoint(x: 60, y: 0)))
        check(a.observe(input(.mouseMoved, 0.6, at: CGPoint(x: 120, y: 0))) == .ignore, "assistive moves spread past 0.5 s ignored")
        a = InputArbiter(tolerance: .assistive)
        check(a.observe(input(.mouseMoved, 0, at: .zero)) == .ignore && a.observe(input(.mouseMoved, 0.4, at: CGPoint(x: 200, y: 0))) == .ignore,
              "assistive needs three moves even when far")
        check(takeover(a.observe(input(.mouseDown, 0.41, at: .zero))) && takeover(a.observe(input(.keyDown, 0.42, key: 1))), "assistive still stops on click and key")

        // Reset clears Esc, motion and modifier history; changing tolerance clears motion.
        a = InputArbiter(tolerance: .standard)
        _ = a.observe(input(.keyDown, 5, key: 53)); _ = a.observe(input(.mouseMoved, 5)); _ = a.observe(input(.mouseMoved, 5.05))
        _ = a.observe(input(.flagsChanged, 5, flags: cmd))
        a.reset()
        check(a.lastEscape == nil && a.lastFlags == 0, "reset clears Esc and modifier state")
        check(takeover(a.observe(input(.keyDown, 5.2, key: 53))), "Esc after reset is not the kill switch")
        check(a.observe(input(.mouseMoved, 5.1)) == .ignore, "move after reset starts a new count")
        check(a.observe(input(.flagsChanged, 5.3, flags: 0)) == .ignore, "reset modifier baseline is empty")
        a = InputArbiter(tolerance: .standard)
        _ = a.observe(input(.mouseMoved, 0)); _ = a.observe(input(.mouseMoved, 0.05))
        a.tolerance = .assistive
        check(a.observe(input(.mouseMoved, 0.1)) == .ignore, "tolerance change clears motion history")
    }

    static func cgEventReduction() {
        // Real CGEvents (created, never posted) reduce to what the arbiter needs, including the tag.
        guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true),
              let click = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 5, y: 6), mouseButton: .left),
              let flags = CGEvent(source: nil) else { return check(false, "create CGEvents") }
        flags.type = .flagsChanged; flags.flags = [.maskCommand, .maskNonCoalesced]
        let k = ObservedInput(type: .keyDown, event: key, time: 1)
        check(k?.kind == .keyDown && k?.keyCode == 53 && k?.isMacCu == false && k?.location == nil, "keyDown reduces with key code")
        tagMacCuEvent(key)
        check(ObservedInput(type: .keyDown, event: key, time: 1)?.isMacCu == true, "tagMacCuEvent marks the event as mac-cu")
        let c = ObservedInput(type: .leftMouseDown, event: click, time: 1)
        check(c?.kind == .mouseDown && c?.location == CGPoint(x: 5, y: 6) && c?.keyCode == nil, "mouse down reduces with location")
        check(ObservedInput(type: .flagsChanged, event: flags, time: 1)?.flags == CGEventFlags.maskCommand.rawValue, "flagsChanged keeps only modifier bits")
        check(ObservedInput(type: .tapDisabledByTimeout, event: key, time: 1) == nil, "tap control events are not input")
        if let source = makeMacCuEventSource(), let sourced = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
            check(ObservedInput(type: .keyDown, event: sourced, time: 1)?.isMacCu == true, "events from the mac-cu source carry the tag")
        } else { check(false, "create tagged source event") }
    }

    static func heldInputs() {
        var t = HeldInputTracker()
        t.record(type: .keyDown, keyCode: 55, delivery: .hid)                      // cmd
        t.record(type: .keyDown, keyCode: 56, delivery: .hid)                      // shift
        t.record(type: .leftMouseDown, location: CGPoint(x: 1, y: 2), delivery: .hid)
        t.record(type: .keyDown, keyCode: 0, delivery: .pid(42))
        t.record(type: .rightMouseDown, location: CGPoint(x: 3, y: 4), delivery: .hid)
        t.record(type: .keyDown, keyCode: 55, delivery: .hid)                      // auto-repeat keeps the first place
        let plan = t.releasePlan.map(\.control)
        check(plan == [.mouse(button: 1), .mouse(button: 0), .key(code: 0), .key(code: 56), .key(code: 55)], "mouse first, then keys in reverse order: \(plan)")
        check(t.releasePlan.first(where: { $0.control == .key(code: 0) })?.delivery == .pid(42), "release keeps the PID delivery")
        check(t.releasePlan.first?.delivery == .hid, "release keeps the HID delivery")

        t.record(type: .keyUp, keyCode: 56, delivery: .hid); t.record(type: .leftMouseUp, delivery: .hid)
        check(t.releasePlan.map(\.control) == [.mouse(button: 1), .key(code: 0), .key(code: 55)], "explicit key and mouse ups clear those entries")
        t.record(type: .otherMouseDown, button: 4, delivery: .hid); t.record(type: .mouseMoved, delivery: .hid); t.record(type: .scrollWheel, delivery: .hid)
        check(t.held.count == 4 && t.releasePlan.first?.control == .mouse(button: 4), "other button tracked; moves and scrolls are not held")

        let events = HeldInputTracker.releaseEvents(for: t.releasePlan, pointer: CGPoint(x: 9, y: 9))
        // Code 55 is Command: CoreGraphics builds a modifier key's release as flagsChanged with no modifiers.
        check(events.map(\.0.type) == [.otherMouseUp, .rightMouseUp, .keyUp, .flagsChanged], "release events are ups in plan order: \(events.map { $0.0.type.rawValue })")
        check(events.allSatisfy { $0.0.getIntegerValueField(.eventSourceUserData) == macCuEventTag && $0.0.flags.isEmpty }, "release events are tagged without modifiers")
        check(events[0].0.getIntegerValueField(.mouseEventButtonNumber) == 4 && events[0].0.location == CGPoint(x: 9, y: 9), "button release at the current pointer")
        check(events.map(\.1) == [.hid, .hid, .pid(42), .hid], "release events keep delivery routes")
        check(HeldInputTracker.releaseEvents(for: t.releasePlan, pointer: nil)[1].0.location == CGPoint(x: 3, y: 4), "without a pointer the press location is used")

        let drained = t.drain()
        check(drained.count == 4 && t.isEmpty && t.drain().isEmpty, "drain returns the plan once and clears")

        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: false) {
            t.record(down, delivery: .hid); check(t.held.map(\.control) == [.key(code: 12)], "CGEvent keyDown is recorded")
            t.record(up, delivery: .hid); check(t.isEmpty, "CGEvent keyUp clears it")
        } else { check(false, "create key events") }
    }

    static func keyboardLayout() {
        // US-ANSI fallback table.
        let us = usANSILayoutKeys
        check(us["a"] == ResolvedKey(code: 0, extraFlags: []) && us["q"] == ResolvedKey(code: 12, extraFlags: []), "US fallback a=0 q=12")
        check(us["1"] == ResolvedKey(code: 18, extraFlags: []) && us["!"] == ResolvedKey(code: 18, extraFlags: .maskShift), "US fallback 1 and !")
        check(us["A"] == ResolvedKey(code: 0, extraFlags: .maskShift) && us["~"] == ResolvedKey(code: 50, extraFlags: .maskShift) && us[" "]?.code == 49, "US fallback A, ~ and space")
        check(us["\""] == ResolvedKey(code: 39, extraFlags: .maskShift) && us["|"] == ResolvedKey(code: 42, extraFlags: .maskShift), "US fallback quote and bar")
        check(buildLayoutKeyMap(from: Data(), fallback: us) == us, "empty layout data yields the fallback")
        check(buildLayoutKeyMap(from: Data([1, 2, 3])).isEmpty, "truncated layout data is rejected")

        // Current layout on this Mac (TIS on the main thread). Codes depend on the selected layout, so check validity and
        // that the base, Shift and digit layers resolve; the ASCII-capable merge keeps Latin letters for non-Latin layouts.
        for ch: Character in ["a", "q", "1", "A", "Q", "!"] {
            let key = resolveLayoutKey(for: ch)
            check(key != nil && key!.code < 128, "layout resolves \(ch): \(String(describing: key))")
        }
        if let a = resolveLayoutKey(for: "a"), let upper = resolveLayoutKey(for: "A") {
            check(a.code == upper.code && a.extraFlags.isEmpty && upper.extraFlags.contains(.maskShift), "A is Shift on the a key")
        }
        check(resolveLayoutKey(for: "a") != resolveLayoutKey(for: "q"), "a and q are different keys")
        check(resolveLayoutKey(for: "\u{1F600}") == nil, "emoji has no key")
        check(!KeyboardLayoutCache.shared.currentLayoutID.isEmpty || resolveLayoutKey(for: "a") == us["a"], "layout ID known or US fallback in use")
        print("keyboard layout: \(KeyboardLayoutCache.shared.currentLayoutID.isEmpty ? "(US-ANSI fallback)" : KeyboardLayoutCache.shared.currentLayoutID)")

        // Off-main lookups wait for the cached table and agree with main-thread lookups.
        var background: ResolvedKey?
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { background = KeyboardLayoutCache.shared.resolve("q"); done.signal() }
        check(done.wait(timeout: .now() + 5) == .success && background == resolveLayoutKey(for: "q"), "background lookup matches")
    }
}
