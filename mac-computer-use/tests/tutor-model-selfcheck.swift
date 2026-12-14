import CoreGraphics
import Foundation

// Headless check of mac-tutor's pure layer: TutorModel.swift, TutorLayout.swift and SecurityBroker.swift's protected-target
// and secure-role rules. Compiled without AppKit sources, so no window, AX call or input path can run. The optional
// argument is the mac-cu-src folder; the Tutor sources there are scanned for input-synthesis and value-read APIs.

/// SecurityBroker.swift throws main.swift's ToolError; this check links SecurityBroker without main.swift.
struct ToolError: Error { let message: String; var stale = false; init(_ m: String, stale: Bool = false) { message = m; self.stale = stale } }

@main struct TutorModelSelfcheck {
    static var failures = 0, checks = 0
    static func check(_ ok: Bool, _ label: String, file: StaticString = #fileID, line: UInt = #line) {
        checks += 1
        if !ok { failures += 1; print("FAIL \(label) (\(file):\(line))") }
    }
    static func expectError(_ label: String, _ body: () throws -> Void) {
        do { try body(); check(false, label + " should throw") } catch { check(error is TutorInputError, label) }
    }

    static let threeSteps: [[String: Any]] = [
        ["title": "손쉬운 사용 열기", "target": ["title": "Accessibility", "role": "AXButton"], "expect": ["kind": "element_appears", "target": ["identifier": "pane"]]],
        ["title": "스위치 켜기", "target_label": "mac-cu", "target": ["identifier": "toggle"], "action_hint": "toggle",
         "expect": ["kind": "checked", "value": true], "auto_advance": true],
        ["id": "done", "title": "결과 확인", "action_hint": "review"],
    ]

    static func main() {
        stateMachine()
        expectations()
        security()
        layout()
        contrast()
        presentation()
        if CommandLine.arguments.count > 1 { sourceScan(URL(fileURLWithPath: CommandLine.arguments[1])) }
        print(failures == 0 ? "PASS tutor model: \(checks) checks (state machine, 6 expectation kinds, security invariants, docking/callout/cutout layout, WCAG contrast, source scan)"
                            : "tutor model: \(failures) of \(checks) checks failed")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: State machine

    static func stateMachine() {
        var e = try! TutorEngine.start(id: "s1", title: "접근성 허용", app: "Calculator", bundleID: "com.apple.calculator", steps: threeSteps)
        check(e.state.status == .active && e.state.current == 0 && e.state.revision == 0 && e.state.lastEvent == "started", "start")
        check(e.state.steps.map(\.status) == [.active, .pending, .pending], "start statuses")
        check(e.state.steps.map(\.id) == ["step-1", "step-2", "done"], "default and explicit ids")
        check(e.state.steps[1].autoAdvance && e.state.steps[1].actionHint == .toggle && e.state.steps[1].targetLabel == "mac-cu", "step fields")
        check(!e.state.protectedSurface, "ordinary app is not protected")
        var revisions = [e.state.revision]
        func rev(_ label: String) { check(e.state.revision > revisions.last!, "revision grows: " + label); revisions.append(e.state.revision) }

        expectError("prev at the first step") { try e.back(by: .user) }
        check(e.state.revision == 0, "refused transition keeps revision")
        try! e.advance(by: .user); rev("next")
        check(e.state.steps.map(\.status) == [.completed, .active, .pending] && e.state.lastEvent == "user_next", "next")
        try! e.back(by: .user); rev("prev")
        check(e.state.steps.map(\.status) == [.active, .pending, .pending] && e.state.lastEvent == "user_prev", "prev returns step to pending")
        try! e.skip(by: .user); rev("skip")
        check(e.state.steps.map(\.status) == [.skipped, .active, .pending] && e.state.lastEvent == "user_skip", "skip")
        try! e.goto(step: 3, by: .agent); rev("goto forward")
        check(e.state.current == 2 && e.state.steps[1].status == .skipped && e.state.lastEvent == "agent_goto", "goto forward skips current")
        try! e.goto(step: 2, by: .agent); rev("goto back")
        check(e.state.current == 1 && e.state.steps[2].status == .pending && e.state.steps[1].status == .active, "goto back")
        expectError("goto 0") { try e.goto(step: 0, by: .agent) }
        expectError("goto 4") { try e.goto(step: 4, by: .agent) }

        // update: patch the current step; a changed target re-arms verification.
        try! e.update(step: nil, patch: ["detail": "오른쪽 스위치", "target": ["identifier": "toggle-2"]], title: "새 제목"); rev("update")
        check(e.currentStep.detail == "오른쪽 스위치" && e.currentStep.target.identifier == "toggle-2" && e.state.title == "새 제목" && e.state.lastEvent == "agent_update", "update")
        expectError("update unknown field") { try e.update(step: 2, patch: ["titel": "x"]) }
        expectError("update id") { try e.update(step: 2, patch: ["id": "x"]) }
        expectError("update bad hint") { try e.update(step: 2, patch: ["action_hint": "drag"]) }

        // Hybrid progression: expectation met -> verified -> auto advance after the confirmation beat.
        var obs = TutorObservation(windowTitle: "W", targetFound: true, role: "AXCheckBox", value: "0", checked: false, fingerprint: "a")
        check(!e.evaluate(obs), "unchecked does not verify")
        obs.checked = true; obs.value = "1"
        check(e.evaluate(obs) && e.currentStep.status == .verified && e.state.lastEvent == "verified", "checked verifies"); rev("verified")
        let verifiedAt = e.state.revision
        check(e.state.autoAdvanceRevision == verifiedAt, "auto advance armed")
        check(!e.fireAutoAdvance(expectedRevision: verifiedAt - 1), "stale auto advance ignored")
        check(e.fireAutoAdvance(expectedRevision: verifiedAt), "auto advance fires"); rev("auto")
        check(e.state.current == 2 && e.state.steps[1].status == .completed && e.state.lastEvent == "auto_next", "auto_next completes the step")
        check(!e.fireAutoAdvance(expectedRevision: verifiedAt), "auto advance fires once")

        // User action between verification and the beat cancels the auto advance.
        var u = try! TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "a", "expect": ["kind": "any_change"], "auto_advance": true], ["title": "b"]])
        _ = u.evaluate(TutorObservation(fingerprint: "1")); _ = u.evaluate(TutorObservation(fingerprint: "2"))
        let r = u.state.revision
        try! u.update(step: 2, patch: ["detail": "d"])
        check(!u.fireAutoAdvance(expectedRevision: r) && u.state.current == 0, "a later transition cancels auto advance")

        // Completion and cancellation.
        try! e.advance(by: .user); rev("complete")
        check(e.state.status == .completed && !e.isActive && e.state.steps[2].status == .completed, "last next completes the session")
        expectError("next after completion") { try e.advance(by: .user) }
        check(!e.cancel(event: "agent_stop"), "cancel after completion is a no-op")
        var c = try! TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "a"]])
        check(c.cancel(event: "user_close") && c.state.status == .cancelled && c.state.lastEvent == "user_close" && c.state.revision == 1, "cancel")
        check(!c.cancel(event: "agent_stop") && c.state.revision == 1, "cancel is idempotent")

        // Resolution events only on lost/restored transitions.
        var t = try! TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "a"]])
        let f = CGRect(x: 10, y: 10, width: 20, height: 20)
        check(!t.setResolution(.focused(frame: f, clipped: false)) && t.state.revision == 0, "first resolution is not an event")
        check(!t.setResolution(.focused(frame: f.offsetBy(dx: 1, dy: 0), clipped: false)), "moving target is not an event")
        check(t.setResolution(.targetNotFound(windowFrame: f)) && t.state.lastEvent == "target_lost", "target_lost")
        check(t.tone == .warning, "lost target shows warning tone")
        check(t.setResolution(.windowOnly(frame: f)) && t.state.lastEvent == "target_restored", "target_restored")

        // Validation.
        expectError("zero steps") { _ = try TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: []) }
        expectError("21 steps") { _ = try TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: Array(repeating: ["title": "x"], count: 21)) }
        expectError("missing title") { _ = try TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["detail": "x"]]) }
        expectError("duplicate ids") { _ = try TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["id": "a", "title": "x"], ["id": "a", "title": "y"]]) }
        expectError("bad expect kind") { _ = try TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "x", "expect": ["kind": "clicked"]]]) }
        expectError("bad rect") { _ = try TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "x", "target": ["rect": ["x": 0, "y": 0, "width": -1, "height": 4]]]]) }
        expectError("unknown target field") { _ = try TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "x", "target": ["label": "y"]]]) }
        let twenty = try? TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: Array(repeating: ["title": "x"], count: 20).enumerated().map { ["id": "s\($0.offset)", "title": "x"] })
        check(twenty?.state.steps.count == 20, "20 steps accepted")
        let longDetail = String(repeating: "가나다라마바사아자차", count: 80)
        let longStep = try? TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "긴 설명", "detail": longDetail]])
        check(longStep?.currentStep.detail?.count == 800, "long detail (>400 chars) preserved up to 2000 chars")

        // Snapshot shape (structuredContent).
        let snap = e.snapshot(extra: ["timedOut": false])
        check(snap["sessionId"] as? String == "s1" && snap["status"] as? String == "completed" && snap["currentStep"] as? Int == 3
              && snap["totalSteps"] as? Int == 3 && snap["protectedSurface"] as? Bool == false && snap["bundleId"] as? String == "com.apple.calculator"
              && (snap["steps"] as? [[String: Any]])?.count == 3 && snap["timedOut"] as? Bool == false && JSONSerialization.isValidJSONObject(snap), "snapshot")
        check(e.summary.contains("step 3/3") && e.summary.contains("rev \(e.state.revision)"), "summary")
        check(revisions == revisions.sorted() && Set(revisions).count == revisions.count, "revision is strictly monotonic")
    }

    // MARK: Expectations

    static func expectations() {
        let found = TutorObservation(windowTitle: "General", targetFound: true, role: "AXCheckBox", value: "1", checked: true, fingerprint: "x")
        let missing = TutorObservation(windowTitle: "General", targetFound: false, fingerprint: "y")
        func eval(_ k: TutorExpectationKind, _ base: TutorObservation?, _ cur: TutorObservation) -> TutorExpectationResult {
            evaluateExpectation(TutorExpectation(kind: k), baseline: base, current: cur)
        }
        check(eval(.checked(true), nil, found) == .satisfied && eval(.checked(false), nil, found) == .unsatisfied, "checked")
        check(eval(.checked(true), nil, missing) == .unsatisfied, "checked needs the target")
        var text = found; text.role = "AXTextField"; text.value = " Hello "; text.checked = nil
        check(eval(.valueEquals("Hello"), nil, text) == .satisfied && eval(.valueEquals("hello!"), nil, text) == .unsatisfied, "value_equals")
        check(eval(.elementAppears, nil, found) == .satisfied && eval(.elementAppears, nil, missing) == .unsatisfied, "element_appears")
        check(eval(.elementDisappears, found, missing) == .satisfied, "element_disappears after it was seen")
        check(eval(.elementDisappears, missing, missing) == .unsatisfied, "element_disappears needs it present at step start")
        check(eval(.elementDisappears, found, found) == .unsatisfied, "element_disappears while present")
        check(eval(.windowTitleContains("gener"), nil, found) == .satisfied && eval(.windowTitleContains("Privacy"), nil, found) == .unsatisfied, "window_title_contains")
        check(eval(.anyChange, nil, found) == .unsatisfied && eval(.anyChange, found, found) == .unsatisfied && eval(.anyChange, found, missing) == .satisfied, "any_change")
        var retitled = found; retitled.windowTitle = "Other"
        check(eval(.anyChange, found, retitled) == .satisfied, "any_change on window title")

        // JSON forms (snake_case and camelCase), defaults and round trip.
        let parsed = try? TutorExpectation(json: ["kind": "valueEquals", "value": 42])
        check(parsed?.kind == .valueEquals("42"), "value_equals coerces integers")
        check((try? TutorExpectation(json: ["kind": "checked"]))?.kind == .checked(true), "checked defaults to true")
        let full = try? TutorExpectation(json: ["kind": "window_title_contains", "value": "Wi-Fi", "target": ["role": "AXWindow"]])
        check(full?.target?.role == "AXWindow" && full.map { (try? TutorExpectation(json: $0.json)) == $0 } == true, "expectation JSON round trip")
        // The engine takes a baseline before any_change can fire.
        var e = try! TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "a", "expect": ["kind": "any_change"]]])
        check(!e.evaluate(found) && e.state.baseline == found, "any_change records a baseline first")
        check(!e.evaluate(found) && e.evaluate(missing), "any_change verifies on the next difference")
    }

    // MARK: Security invariants

    static func security() {
        // Protected surfaces are labelled, not refused.
        for (name, id) in [("System Settings", "com.apple.systempreferences"), ("시스템 설정", nil), ("Keychain Access", "com.apple.keychainaccess"),
                           ("Passwords", "com.apple.Passwords"), ("SecurityAgent", "com.apple.SecurityAgent"), ("x", "com.apple.tcc.whatever")] as [(String, String?)] {
            check(isProtectedTutorTarget(name: name, bundleID: id), "protected: \(name)")
            let e = try? TutorEngine.start(title: nil, app: name, bundleID: id, steps: [["title": "토글 켜기", "action_hint": "type"]])
            check(e?.state.protectedSurface == true && (e?.snapshot()["protectedSurface"] as? Bool) == true && e?.tone == .protected, "protectedSurface flag: \(name)")
            check(e.map { TutorPaneContent(engine: $0).chipText.contains("직접 입력") && TutorPaneContent(engine: $0).statusText == "🛡 보호 화면 · 직접 조작" } == true, "protected pane copy: \(name)")
        }
        check(!isProtectedTutorTarget(name: "Calculator", bundleID: "com.apple.calculator"), "Calculator is not protected")

        // Secure roles and credential sheets never yield a value, whatever the caller passed.
        let secret = "fixture-secret-must-not-appear"
        for (role, subrole, sheet) in [("AXSecureTextField", nil, false), ("AXTextField", "AXSecureTextField", false), ("axsecuretextfield", nil, false),
                                       ("AXTextField", nil, true), ("AXCheckBox", nil, true)] as [(String, String?, Bool)] {
            let v = sanitizeTutorObservation(role: role, subrole: subrole, inCredentialSheet: sheet, rawValue: secret)
            check(v.value == nil && v.redacted, "redacted: \(role)/\(subrole ?? "-")/sheet=\(sheet)")
        }
        let plain = sanitizeTutorObservation(role: "AXTextField", subrole: nil, inCredentialSheet: false, rawValue: "visible")
        check(plain.value == "visible" && !plain.redacted, "ordinary text field value is kept")

        // value_equals and checked are refused on secure/credential observations, even if a value slipped through.
        let secure = TutorObservation(windowTitle: "Login", targetFound: true, role: "AXSecureTextField", value: secret, redacted: false, fingerprint: "f")
        if case .refused = evaluateExpectation(TutorExpectation(kind: .valueEquals(secret)), baseline: nil, current: secure) {} else { check(false, "value_equals refused on AXSecureTextField") }
        let sheet = TutorObservation(windowTitle: "Login", targetFound: true, role: "AXTextField", value: nil, redacted: true, fingerprint: "f")
        if case .refused = evaluateExpectation(TutorExpectation(kind: .valueEquals("x")), baseline: nil, current: sheet) {} else { check(false, "value_equals refused in credential sheet") }
        if case .refused = evaluateExpectation(TutorExpectation(kind: .checked(true)), baseline: nil, current: sheet) {} else { check(false, "checked refused in credential sheet") }
        var e = try! TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "암호 입력", "expect": ["kind": "value_equals", "value": secret]]])
        check(!e.evaluate(secure) && e.currentStep.status == .active, "a secure value never verifies a step")
        check(!"\(e.snapshot())".contains(secret) && !e.summary.contains(secret), "snapshot and summary carry no secure value")
    }

    // MARK: Layout

    static func layout() {
        let vis = CGRect(x: 0, y: 0, width: 1920, height: 1080), pane = CGSize(width: 340, height: 260)
        func noOverlap(_ a: CGRect, _ b: CGRect) -> Bool { let i = a.intersection(b); return i.isNull || i.width <= 0.5 || i.height <= 0.5 }

        let mid = CGRect(x: 600, y: 300, width: 600, height: 500), target = CGRect(x: 1000, y: 700, width: 80, height: 24)
        let right = TutorLayout.placePane(windowFrame: mid, targetFrame: target, screenVisibleFrame: vis, paneSize: pane, userOrigin: nil)
        check(right.dock == .right && right.frame.minX == mid.maxX + 12 && right.frame.maxY == mid.maxY, "dock right, top-aligned, 12 pt gap")

        let nearRight = CGRect(x: 1300, y: 300, width: 600, height: 500)
        let left = TutorLayout.placePane(windowFrame: nearRight, targetFrame: CGRect(x: 1400, y: 600, width: 40, height: 20), screenVisibleFrame: vis, paneSize: pane, userOrigin: nil)
        check(left.dock == .left && left.frame.maxX == nearRight.minX - 12, "dock left when the right side is off screen")

        let wide = CGRect(x: 100, y: 400, width: 1720, height: 600)
        let bottom = TutorLayout.placePane(windowFrame: wide, targetFrame: CGRect(x: 300, y: 800, width: 60, height: 20), screenVisibleFrame: vis, paneSize: pane, userOrigin: nil)
        check(bottom.dock == .bottom && bottom.frame.maxY == wide.minY - 12 && bottom.frame.maxX == wide.maxX, "dock bottom-right below a wide window")

        let full = vis
        let ctarget = CGRect(x: 1700, y: 950, width: 120, height: 40)
        let corner = TutorLayout.placePane(windowFrame: full, targetFrame: ctarget, screenVisibleFrame: vis, paneSize: pane, userOrigin: nil)
        check(corner.dock == .screenCorner && vis.contains(corner.frame) && noOverlap(corner.frame, ctarget.insetBy(dx: -5, dy: -5)), "screen corner avoids the target")
        let freeCorner = TutorLayout.placePane(windowFrame: full, targetFrame: CGRect(x: 100, y: 100, width: 10, height: 10), screenVisibleFrame: vis, paneSize: pane, userOrigin: nil)
        check(freeCorner.frame.maxX == vis.maxX - 12 && freeCorner.frame.maxY == vis.maxY - 12, "top-right corner of the visible frame")

        let dragged = TutorLayout.placePane(windowFrame: mid, targetFrame: target, screenVisibleFrame: vis, paneSize: pane, userOrigin: CGPoint(x: 1800, y: -50))
        check(dragged.dock == .user && vis.contains(dragged.frame) && dragged.frame.origin == CGPoint(x: 1580, y: 0), "user origin clamped to the visible frame")
        let kept = TutorLayout.placePane(windowFrame: mid, targetFrame: target, screenVisibleFrame: vis, paneSize: pane, userOrigin: CGPoint(x: 40, y: 50))
        check(kept.frame.origin == CGPoint(x: 40, y: 50), "user origin preserved")

        // Many windows and targets: docked panes never cover the target and stay on screen.
        var placements = 0
        for wx in stride(from: 0.0, through: 1500, by: 250) { for wy in stride(from: 0.0, through: 600, by: 200) {
            let w = CGRect(x: wx, y: wy, width: 420, height: 480)
            for (tx, ty) in [(0.1, 0.1), (0.9, 0.9), (0.5, 0.5), (0.95, 0.05)] {
                let t = CGRect(x: w.minX + w.width * tx - 20, y: w.minY + w.height * ty - 10, width: 40, height: 20)
                let p = TutorLayout.placePane(windowFrame: w, targetFrame: t, screenVisibleFrame: vis, paneSize: pane, userOrigin: nil)
                placements += 1
                check(vis.contains(p.frame) && noOverlap(p.frame, t.insetBy(dx: -5, dy: -5)), "pane avoids target \(w) \(t)")
            }
        } }

        // Callout: above first, then below/right/left; inside the window and off the target.
        let win = CGRect(x: 100, y: 100, width: 800, height: 600), size = CGSize(width: 160, height: 22)
        let above = TutorLayout.placeCallout(targetFrame: CGRect(x: 400, y: 400, width: 100, height: 30), windowFrame: win, calloutSize: size)
        check(above.side == .top && above.fits && above.frame.minY == 435 + 6, "callout above")
        let below = TutorLayout.placeCallout(targetFrame: CGRect(x: 400, y: 660, width: 100, height: 30), windowFrame: win, calloutSize: size)
        check(below.side == .bottom && below.fits, "callout flips below near the top edge")
        let rightSide = TutorLayout.placeCallout(targetFrame: CGRect(x: 110, y: 110, width: 100, height: 580), windowFrame: win, calloutSize: size)
        check(rightSide.side == .right && rightSide.fits, "callout right of a tall target")
        let leftSide = TutorLayout.placeCallout(targetFrame: CGRect(x: 700, y: 110, width: 190, height: 580), windowFrame: win, calloutSize: size)
        check(leftSide.side == .left && leftSide.fits, "callout left of a tall target at the right edge")
        let clampedX = TutorLayout.placeCallout(targetFrame: CGRect(x: 102, y: 300, width: 20, height: 20), windowFrame: win, calloutSize: size)
        check(clampedX.fits && clampedX.frame.minX >= win.minX, "callout slides inside the window")
        for t in [CGRect(x: 120, y: 120, width: 30, height: 30), CGRect(x: 850, y: 650, width: 40, height: 40), CGRect(x: 450, y: 380, width: 120, height: 60)] {
            let c = TutorLayout.placeCallout(targetFrame: t, windowFrame: win, calloutSize: size)
            check(c.fits && win.contains(c.frame) && noOverlap(c.frame, t.insetBy(dx: -5, dy: -5)), "callout never covers \(t)")
        }

        // Cutout: 5 pt outset, 10 pt radius, clipped edges and off-screen edge.
        let cut = TutorLayout.spotlightCutout(targetFrame: CGRect(x: 300, y: 300, width: 100, height: 40), windowFrame: win)
        check(cut.rect == CGRect(x: 295, y: 295, width: 110, height: 50) && cut.cornerRadius == 10 && cut.clippedEdges.isEmpty && cut.offscreenEdge == nil, "cutout outset")
        let clip = TutorLayout.spotlightCutout(targetFrame: CGRect(x: 100, y: 680, width: 100, height: 40), windowFrame: win)
        check(clip.clippedEdges.contains(.top) && clip.clippedEdges.contains(.left) && win.contains(clip.rect), "clipped cutout stays in the window")
        let off = TutorLayout.spotlightCutout(targetFrame: CGRect(x: 300, y: 20, width: 50, height: 20), windowFrame: win)
        check(off.offscreenEdge == .bottom && off.rect.isNull, "target below the window is off screen (bottom)")
        let offR = TutorLayout.spotlightCutout(targetFrame: CGRect(x: 1200, y: 300, width: 50, height: 20), windowFrame: win)
        check(offR.offscreenEdge == .right, "target right of the window")
        let ak = TutorLayout.appKitRect(fromTopLeft: CGRect(x: 10, y: 20, width: 30, height: 40), primaryScreenHeight: 1000)
        check(ak == CGRect(x: 10, y: 940, width: 30, height: 40), "AX top-left to AppKit conversion")
        let edge = TutorLayout.edgeIndicator(edge: .bottom, windowFrame: win, size: size)
        check(win.contains(edge) && edge.minY == win.minY + 10, "edge indicator sits inside the window edge")
        check(placements == 112, "layout sweep ran")
    }

    // MARK: Contrast

    static func contrast() {
        for dark in [false, true] {
            let bg = TutorPalette.chipBackground(dark: dark)
            for tone in TutorTone.allCases {
                let text = TutorLayout.contrastRatio(foreground: TutorPalette.text(tone, dark: dark), background: bg)
                check(text >= 4.5, "AA text \(tone) dark=\(dark): \(String(format: "%.2f", text))")
                let ring = TutorLayout.contrastRatio(foreground: TutorPalette.ring(tone, dark: dark), background: bg)
                check(ring >= 3.0, "non-text ring \(tone) dark=\(dark): \(String(format: "%.2f", ring))")
            }
        }
        check(TutorLayout.contrastRatio(foreground: TutorPalette.white, background: TutorPalette.verifiedFill) >= 4.5, "white on verified fill")
        check(abs(TutorLayout.contrastRatio(foreground: TutorRGB(0x000000), background: TutorRGB(0xFFFFFF)) - 21) < 0.01, "black/white is 21:1")
        check(TutorLayout.contrastRatio(foreground: TutorRGB(0x248A3D), background: TutorRGB(0xFFFFFF)) < 4.5, "spec #248A3D is below AA as text (ring only)")
    }

    // MARK: Pane copy

    static func presentation() {
        var e = try! TutorEngine.start(title: nil, app: "Finder", bundleID: "com.apple.finder", steps: threeSteps)
        var c = TutorPaneContent(engine: e, windowName: "Downloads")
        check(c.stepPill == "1 / 3" && c.statusText == "● 진행 중" && c.tone == .active && !c.canGoBack && c.primaryTitle == "다음", "active pane")
        check(c.rows.map(\.mark) == ["●", "○", "○"] && c.callout.hasPrefix("[1] 클릭 · Accessibility"), "checklist and callout")
        try! e.advance(by: .user)
        _ = e.evaluate(TutorObservation(targetFound: true, role: "AXCheckBox", value: "1", checked: true))
        c = TutorPaneContent(engine: e)
        check(c.verified && c.tone == .verified && c.statusText == "✓ 완료 감지됨" && c.canGoBack && c.rows.map(\.mark) == ["✓", "✓", "○"], "verified pane")
        check(c.chipText == "◎ 켜기/끄기 · mac-cu", "target chip uses target_label")
        try! e.skip(by: .user)
        c = TutorPaneContent(engine: e)
        check(c.isLastStep && c.primaryTitle == "완료" && c.rows.map(\.mark) == ["✓", "↷", "●"], "last step and skipped mark")
        e.setResolution(.windowHidden); e.setResolution(.targetNotFound(windowFrame: .zero))
        c = TutorPaneContent(engine: e)
        check(c.tone == .warning && c.showRecover && c.statusText == "⚠ 창/요소 확인 필요", "warning pane")
        c = TutorPaneContent(engine: try! TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: [["title": "x"]]), appFrontmost: false)
        check(c.tone == .warning && c.showRecover && c.statusText == "⚠ 대상 앱이 뒤에 있음", "background target app")
    }

    // MARK: Source scan

    /// Tutor files hold no input synthesis or AX writes; kAXRaiseAction is the only AX action and kAXValueAttribute is read once.
    static func sourceScan(_ folder: URL) {
        let files = ["TutorModel.swift", "TutorLayout.swift", "TutorOverlay.swift", "TutorRuntime.swift"]
        var all = ""
        for name in files {
            guard let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) else { check(false, "read \(name)"); continue }
            let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            for banned in ["CGEvent", "AXUIElementSetAttributeValue", "axSet(", "axPerform(", "postKey", "deliver(", "AXUIElementPostKeyboardEvent", "typeText", "performClick"] {
                check(!code.contains(banned), "\(name) has no \(banned)")
            }
            if name != "TutorRuntime.swift" { check(!code.contains("AXUIElementPerformAction") && !code.contains("AXUIElementCopyAttributeValue"), "\(name) makes no AX calls") }
            if name == "TutorModel.swift" || name == "TutorLayout.swift" { check(!code.contains("import AppKit") && !code.contains("import ApplicationServices"), "\(name) imports no AppKit") }
            all += code
        }
        let actions = all.components(separatedBy: "AXUIElementPerformAction(").dropFirst()
        check(actions.count == 1 && actions.allSatisfy { $0.prefix(60).contains("kAXRaiseAction") }, "kAXRaiseAction is the only AX action")
        check(all.components(separatedBy: "kAXValueAttribute as CFString").count == 2, "one guarded kAXValueAttribute read")
    }
}
