import AppKit

// Tutor Pane and UI Focusing Spotlight without a target app: both panels are built, rendered into offscreen bitmaps
// and driven through their buttons and key handlers, but never ordered onto the screen, never activated and never
// pointed at a live window. Launch only through native_check_support.py --selfcheck (docs/native-check-safety.md).

/// SecurityBroker.swift throws main.swift's ToolError; this check links SecurityBroker without main.swift.
struct ToolError: Error { let message: String; var stale = false; init(_ m: String, stale: Bool = false) { message = m; self.stale = stale } }

@main
struct TutorUISelfcheck {
    static var failures = 0, checks = 0
    static func check(_ ok: Bool, _ label: String, line: UInt = #line) {
        checks += 1
        if !ok { failures += 1; print("FAIL \(label) (line \(line))") }
    }

    static let steps: [[String: Any]] = [
        ["title": "손쉬운 사용을 엽니다", "detail": "왼쪽 목록에서 개인정보 보호 및 보안 아래에 있습니다.", "target_label": "손쉬운 사용",
         "target": ["title": "Accessibility"], "expect": ["kind": "checked"]],
        ["title": "mac-cu 스위치를 켭니다", "target_label": "mac-cu", "action_hint": "toggle", "expect": ["kind": "checked"]],
        ["title": "암호를 직접 입력합니다", "target_label": "암호", "action_hint": "type"],
        ["title": "결과를 확인합니다", "action_hint": "review"],
    ]

    /// Renders a window's content into a bitmap without showing the window; returns the opaque-pixel ratio and a color digest.
    @MainActor static func snapshot(_ window: NSWindow) -> (coverage: Double, digest: [UInt8]) {
        let view = window.contentView!; view.layoutSubtreeIfNeeded()
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        var opaque = 0, total = 0, digest = [UInt8](repeating: 0, count: 3)
        var sums = [Int](repeating: 0, count: 3)
        for y in stride(from: 0, to: rep.pixelsHigh, by: 4) { for x in stride(from: 0, to: rep.pixelsWide, by: 4) {
            total += 1
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if c.alphaComponent > 0.05 { opaque += 1 }
            sums[0] += Int(c.redComponent * 255); sums[1] += Int(c.greenComponent * 255); sums[2] += Int(c.blueComponent * 255)
        } }
        for i in 0..<3 { digest[i] = UInt8(sums[i] / max(total, 1)) }
        return (Double(opaque) / Double(max(total, 1)), digest)
    }

    @MainActor static func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
    @MainActor static func rgb(_ c: NSColor, in appearance: NSAppearance) -> TutorRGB {
        var out = TutorRGB(0)
        appearance.performAsCurrentDrawingAppearance {
            let s = c.usingColorSpace(.sRGB)!
            out = TutorRGB(UInt32((s.redComponent * 255).rounded()) << 16 | UInt32((s.greenComponent * 255).rounded()) << 8 | UInt32((s.blueComponent * 255).rounded()))
        }
        return out
    }
    @MainActor static func cgRGB(_ c: CGColor) -> TutorRGB {
        let s = c.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)!.components!
        return TutorRGB(UInt32((s[0] * 255).rounded()) << 16 | UInt32((s[1] * 255).rounded()) << 8 | UInt32((s[2] * 255).rounded()))
    }
    @MainActor static func key(_ code: UInt16, _ chars: String, command: Bool) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : [], timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    @MainActor static func run() {
        let before = Set(NSApp.windows.map { ObjectIdentifier($0) })
        var engine = try! TutorEngine.start(title: "접근성 허용", app: "Calculator", bundleID: "com.apple.calculator", steps: steps)
        let pane = TutorPaneWindow(), spotlight = TutorSpotlightWindow()
        var actions: [TutorPaneAction] = []
        pane.onAction = { actions.append($0) }

        // Window contracts: non-activating, floating, click-through spotlight.
        check(spotlight.ignoresMouseEvents, "spotlight ignores mouse events")
        check(spotlight.styleMask.contains(.nonactivatingPanel) && spotlight.styleMask.contains(.borderless) && !spotlight.canBecomeKey, "spotlight is a non-activating borderless panel")
        check(spotlight.level == .floating && spotlight.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]), "spotlight level and spaces")
        check(pane.styleMask.contains(.nonactivatingPanel) && pane.isMovableByWindowBackground && !pane.hidesOnDeactivate && pane.becomesKeyOnlyIfNeeded, "pane is a draggable non-activating panel")
        check(pane.level.rawValue > spotlight.level.rawValue, "pane floats above the spotlight")
        check(pane.allButtons.allSatisfy { $0.acceptsFirstMouse(for: nil) }, "every pane button acts on the first click")

        // 1. Active.
        pane.appearance = NSAppearance(named: .aqua)
        pane.render(TutorPaneContent(engine: engine, windowName: "계산기"), appIcon: nil)
        check(pane.frame.width == 340 && pane.frame.height >= 208, "active pane 340 pt wide, ≥ 208 pt tall (\(pane.frame.size))")
        check(pane.statusText == "● 진행 중" && pane.content?.stepPill == "1 / 4" && !pane.prevButton.isEnabled && pane.primaryButton.title == "다음", "active state")
        check(pane.frontButton.isHidden, "no recovery button while active")
        for b in pane.allButtons {
            let ax = b.accessibilityLabel() ?? ""
            check(!ax.isEmpty && ax.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) } && !(b.toolTip ?? "").isEmpty, "button AX label and tooltip: \(b.title) → \(ax)")
        }
        check(pane.chipButton.title == "◎ 클릭 · 손쉬운 사용", "target chip text")

        // Buttons and shortcuts report actions; nothing else runs.
        for (button, expected) in [(pane.recheckButton!, TutorPaneAction.recheck), (pane.skipButton!, .skip), (pane.primaryButton!, .next),
                                   (pane.chipButton!, .focusTarget), (pane.closeButton!, .close)] {
            actions.removeAll(); button.performClick(nil)
            check(actions == [expected], "\(button.accessibilityLabel() ?? "") → \(expected)")
        }
        actions.removeAll()
        check(pane.performKeyEquivalent(with: key(124, "\u{F703}", command: true)) && actions == [.next], "⌘→ next")
        actions.removeAll()
        check(pane.performKeyEquivalent(with: key(15, "r", command: true)) && actions == [.recheck], "⌘R recheck")
        actions.removeAll(); _ = pane.performKeyEquivalent(with: key(123, "\u{F702}", command: true))
        check(actions.isEmpty, "⌘← disabled on the first step")
        actions.removeAll(); pane.cancelOperation(nil); check(actions == [.close], "Esc closes")

        // 2. Verified (step 2, verified expectation).
        try! engine.advance(by: .user)
        _ = engine.evaluate(TutorObservation(targetFound: true, role: "AXCheckBox", value: "1", checked: true))
        pane.render(TutorPaneContent(engine: engine), appIcon: nil)
        check(pane.statusText == "✓ 완료 감지됨" && pane.prevButton.isEnabled && pane.primaryButton.bezelColor != nil, "verified state highlights 다음")
        check(pane.primaryButton.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .white, "white title on the verified fill")
        actions.removeAll(); pane.prevButton.performClick(nil); check(actions == [.prev], "이전 → prev")
        actions.removeAll(); check(pane.performKeyEquivalent(with: key(123, "\u{F702}", command: true)) && actions == [.prev], "⌘← prev")

        // 3. Protected surface.
        var guarded = try! TutorEngine.start(title: nil, app: "System Settings", bundleID: "com.apple.systempreferences", steps: steps)
        try! guarded.goto(step: 3, by: .agent)
        pane.render(TutorPaneContent(engine: guarded, windowName: "개인정보 보호 및 보안"), appIcon: nil)
        check(pane.statusText == "🛡 보호 화면 · 직접 조작" && pane.chipButton.title == "◎ 직접 입력 · 암호", "protected state")

        // 4. Warning / recovery.
        guarded.setResolution(.focused(frame: .zero, clipped: false)); guarded.setResolution(.targetNotFound(windowFrame: .zero))
        pane.render(TutorPaneContent(engine: guarded), appIcon: nil)
        check(pane.statusText == "⚠ 창/요소 확인 필요" && !pane.frontButton.isHidden, "warning state shows 창 앞으로")
        actions.removeAll(); pane.frontButton.performClick(nil); check(actions == [.bringFront], "창 앞으로 → bringFront")

        // 5. Collapsed pill, expanded checklist (including 20-step scroll cap), and finished state.
        pane.render(TutorPaneContent(engine: engine), appIcon: nil)
        let expandedHeight = pane.frame.height
        actions.removeAll(); pane.checklistButton.performClick(nil)
        check(actions == [.checklist(true)] && pane.isChecklistExpanded && pane.frame.height > expandedHeight, "checklist expands the pane")
        check(pane.checklistRowTexts == ["✓ 1. 손쉬운 사용을 엽니다", "✓ 2. mac-cu 스위치를 켭니다", "○ 3. 암호를 직접 입력합니다", "○ 4. 결과를 확인합니다"], "checklist rows \(pane.checklistRowTexts)")
        check(pane.frame.height <= TutorLayout.maxExpandedPaneHeight, "expanded checklist stays within max height \(pane.frame.height)")
        // 20-step checklist caps height and scrolls instead of overflowing the screen.
        let many = try! TutorEngine.start(title: "긴 안내", app: "Calculator", bundleID: "com.apple.calculator",
                                          steps: (1...20).map { ["title": "단계 \($0) 진행"] })
        pane.render(TutorPaneContent(engine: many), appIcon: nil)
        check(pane.frame.height <= TutorLayout.maxExpandedPaneHeight, "20-step checklist stays bounded (\(pane.frame.height))")

        // Long title and detail never truncate at 2 lines; medium detail expands without scrolling, very long detail
        // scrolls inside detailScroll while keeping the footer visible (including with an expanded checklist), and
        // repeated renders of the same step keep the user's scroll position until the step changes.
        pane.setChecklistExpanded(false)
        check(pane.titleTextField.maximumNumberOfLines == 0 && pane.titleTextField.lineBreakMode == .byWordWrapping, "title wraps without a 2-line cap")
        check(pane.detailTextField.maximumNumberOfLines == 0 && pane.detailTextField.lineBreakMode == .byWordWrapping, "detail wraps without a 2-line cap")
        let mediumDetail = "시스템 설정에서 개인정보 보호 및 보안 항목을 연 뒤 손쉬운 사용 목록에서 mac-cu를 찾아 오른쪽 스위치를 켜세요. 목록에 보이지 않으면 아래 추가 버튼을 눌러 선택할 수 있습니다."
        let hugeDetail = Array(repeating: "긴 단계 설명이 잘리지 않고 끝까지 표시되는지 확인합니다. 내용이 패널 최대 높이를 넘으면 스크롤 영역으로 전환되어 하단 버튼을 가리지 않습니다.", count: 10).joined(separator: "\n")
        let longSteps: [[String: Any]] = [
            ["title": "개인정보 보호 및 보안에서 손쉬운 사용 권한을 허용하고 mac-cu 스위치를 켠 뒤 다시 시도합니다", "detail": mediumDetail],
            ["title": "매우 긴 설명이 포함된 다음 단계", "detail": hugeDetail],
        ]
        var longEngine = try! TutorEngine.start(title: "긴 설명 검사", app: "Calculator", bundleID: "com.apple.calculator", steps: longSteps)
        pane.render(TutorPaneContent(engine: longEngine), appIcon: nil)
        let medDetailHeight = pane.detailTextField.frame.height
        let medScrollHeight = pane.detailScrollView.frame.height
        let medFooterRect = pane.footerView.convert(pane.footerView.bounds, to: pane.contentView!)
        check(medDetailHeight > 45 && medScrollHeight >= medDetailHeight - 0.5 && !pane.detailScrollView.hasVerticalScroller,
              "medium multi-line detail renders in full without scrolling (text=\(medDetailHeight), scroll=\(medScrollHeight))")
        check(pane.contentView!.bounds.contains(medFooterRect), "footer stays inside pane bounds for medium detail (\(medFooterRect) in \(pane.contentView!.bounds))")

        try! longEngine.advance(by: .user)
        pane.render(TutorPaneContent(engine: longEngine), appIcon: nil)
        let hugeDetailHeight = pane.detailTextField.frame.height
        let hugeScrollHeight = pane.detailScrollView.frame.height
        let hugeFooterRect = pane.footerView.convert(pane.footerView.bounds, to: pane.contentView!)
        check(pane.frame.height <= TutorLayout.maxExpandedPaneHeight, "huge detail keeps pane within max height (\(pane.frame.height))")
        check(hugeDetailHeight > hugeScrollHeight && pane.detailScrollView.hasVerticalScroller,
              "very long detail enables scrolling instead of truncating (text=\(hugeDetailHeight), scroll=\(hugeScrollHeight))")
        check(pane.contentView!.bounds.contains(hugeFooterRect), "footer stays inside pane bounds for huge detail (\(hugeFooterRect) in \(pane.contentView!.bounds))")

        // Repeated polling render of the same step preserves scroll offset; step change resets to top.
        pane.detailScrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: 40))
        pane.detailScrollView.reflectScrolledClipView(pane.detailScrollView.contentView)
        pane.render(TutorPaneContent(engine: longEngine), appIcon: nil)
        check(abs(pane.detailScrollView.contentView.bounds.origin.y - 40) < 1, "same-step re-render preserves detail scroll offset")
        pane.setChecklistExpanded(true)
        let bothFooterRect = pane.footerView.convert(pane.footerView.bounds, to: pane.contentView!)
        check(pane.frame.height <= TutorLayout.maxExpandedPaneHeight && pane.detailScrollView.frame.height >= 44 && pane.contentView!.bounds.contains(bothFooterRect),
              "huge detail + expanded checklist both fit without clipping footer")
        pane.setChecklistExpanded(false)
        try! longEngine.back(by: .user)
        pane.render(TutorPaneContent(engine: longEngine), appIcon: nil)
        check(pane.detailScrollView.contentView.bounds.origin.y == 0, "step change resets detail scroll to top")

        // Completed state hides prev/skip/recheck and leaves only 닫기.
        var doneEngine = try! TutorEngine.start(title: nil, app: "Calculator", bundleID: "com.apple.calculator", steps: [["title": "완료"]])
        try! doneEngine.advance(by: .user)
        pane.render(TutorPaneContent(engine: doneEngine), appIcon: nil)
        check(pane.prevButton.isHidden && pane.skipButton.isHidden && pane.recheckButton.isHidden && pane.primaryButton.title == "닫기", "finished state shows only 닫기")
        // Verify footer buttons fit inside the 312 pt inner width without overlap.
        pane.render(TutorPaneContent(engine: engine), appIcon: nil)
        let footerMaxX = [pane.prevButton!, pane.skipButton!, pane.primaryButton!].map { $0.frame.maxX }.max() ?? 0
        check(footerMaxX <= TutorLayout.paneWidth - 28 + 0.5, "footer buttons fit inside 312 pt (\(footerMaxX))")
        let top = pane.frame.maxY
        actions.removeAll(); pane.collapseButton.performClick(nil)
        check(actions == [.collapse(true)] && pane.isCollapsed && pane.frame.height == 44 && pane.frame.width == 340 && abs(pane.frame.maxY - top) < 0.5, "collapsed 340 × 44 pill keeps its top edge")
        check(pane.collapseButton.accessibilityLabel() == "튜터 창 펼치기" && pane.primaryButton.superview?.isHiddenOrHasHiddenAncestor == true, "collapsed pill hides the body")
        pane.collapseButton.performClick(nil)
        check(!pane.isCollapsed && pane.frame.height > 44, "expand again")

        // Dragging is reported; programmatic placement is not.
        actions.removeAll(); pane.place(CGRect(x: 40, y: 40, width: pane.frame.width, height: pane.frame.height))
        check(actions.isEmpty, "programmatic placement is not a drag")
        pane.setFrameOrigin(CGPoint(x: 60, y: 70))
        check(actions == [.moved(CGPoint(x: 60, y: 70))], "user drag reports its origin")

        // Light and Dark: semantic status text keeps WCAG AA on the status chip; both appearances draw.
        var digests: [[UInt8]] = []
        for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
            let appearance = NSAppearance(named: name)!
            pane.appearance = appearance
            for (state, tone) in [(engine, TutorTone.verified), (guarded, TutorTone.warning)] {
                pane.render(TutorPaneContent(engine: state), appIcon: nil)
                let label = descendants(pane.contentView!).compactMap { $0 as? NSTextField }.first { $0.stringValue == pane.statusText }!
                let fg = rgb(label.textColor!, in: appearance), bg = cgRGB(label.superview!.superview!.layer!.backgroundColor!)
                check(fg == TutorPalette.text(tone, dark: dark), "status text color \(tone) dark=\(dark)")
                let ratio = TutorLayout.contrastRatio(foreground: fg, background: bg)
                check(ratio >= 4.5, "WCAG AA \(tone) dark=\(dark): \(String(format: "%.2f", ratio))")
            }
            pane.render(TutorPaneContent(engine: try! TutorEngine.start(title: nil, app: "A", bundleID: nil, steps: steps)), appIcon: nil)
            let shot = snapshot(pane)
            check(shot.coverage > 0.5, "pane renders (\(name.rawValue)) coverage \(shot.coverage)")
            digests.append(shot.digest)
        }
        check(digests[0] != digests[1], "Light and Dark render differently \(digests)")

        // Spotlight: cutout, ring, callout, reduce motion, window-only and off-screen states.
        let win = CGRect(x: 200, y: 200, width: 800, height: 560), screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let target = CGRect(x: 500, y: 500, width: 120, height: 28)
        for (name, dark) in [(NSAppearance.Name.aqua, false), (.darkAqua, true)] {
            spotlight.appearance = NSAppearance(named: name)
            spotlight.render(TutorSpotlightModel(windowFrame: win, screenFrame: screen, target: target, offscreenEdge: nil,
                                                 tone: dark ? .protected : .active, callout: "[1] 클릭 · 손쉬운 사용", reduceMotion: false))
            check(spotlight.frame == win.insetBy(dx: -16, dy: -16), "spotlight bounded to the target window + 16 pt")
            check(spotlight.cutout?.rect == target.insetBy(dx: -5, dy: -5) && spotlight.cutout?.cornerRadius == 10, "cutout -5 pt / 10 pt")
            check(spotlight.isPulsing && !spotlight.bracketsVisible, "ring breathes without Reduce Motion")
            check(spotlight.calloutText == "[1] 클릭 · 손쉬운 사용" && spotlight.calloutPlacement?.fits == true, "callout pill")
            if let c = spotlight.calloutPlacement?.frame { check(win.contains(c) && c.intersection(target.insetBy(dx: -5, dy: -5)).isEmpty, "callout inside the window, off the target") }
            check(spotlight.scrimPath?.boundingBox == CGRect(x: 16, y: 16, width: 800, height: 560), "scrim covers only the target window")
            let shot = snapshot(spotlight)
            check(shot.coverage > 0.5, "spotlight scrim draws (\(name.rawValue))")
        }
        spotlight.render(TutorSpotlightModel(windowFrame: win, screenFrame: screen, target: target, offscreenEdge: nil, tone: .verified,
                                             callout: "[2] 켜기/끄기 · mac-cu", reduceMotion: true))
        check(!spotlight.isPulsing && spotlight.bracketsVisible, "Reduce Motion: no pulse, static corner brackets")
        spotlight.pulse(); check(!spotlight.isPulsing, "pulse is a no-op under Reduce Motion")
        spotlight.render(TutorSpotlightModel(windowFrame: win, screenFrame: screen, target: nil, offscreenEdge: nil, tone: .active, callout: "[1] 확인 · 대상 창", reduceMotion: false))
        check(spotlight.cutout == nil && spotlight.calloutText == "[1] 확인 · 대상 창", "window-only outline")
        spotlight.render(TutorSpotlightModel(windowFrame: win, screenFrame: screen, target: CGRect(x: 500, y: 20, width: 40, height: 20), offscreenEdge: .bottom,
                                             tone: .warning, callout: "x", reduceMotion: false))
        check(spotlight.edgeIndicatorText.contains("↓ 아래쪽") && spotlight.calloutText.isEmpty, "off-screen edge indicator")

        // Clean teardown: nothing was shown, nothing remains.
        pane.onAction = nil
        spotlight.hideSpotlight(); spotlight.close(); pane.close()
        let visible = NSApp.windows.filter { $0.isVisible && !before.contains(ObjectIdentifier($0)) }
        check(visible.isEmpty && !pane.isVisible && !spotlight.isVisible, "no tutor window is visible after close")
        check(NSApp.isActive == false, "the check never activated itself")
        print(failures == 0 ? "PASS tutor UI: \(checks) checks (active, verified, protected, warning/recovery, collapsed pill + checklist; buttons, shortcuts, AX labels, click-through spotlight, Reduce Motion, Light/Dark WCAG AA, 0 visible windows)"
                            : "tutor UI: \(failures) of \(checks) checks failed")
    }

    static func main() {
        admitNativeSelfcheck()
        let app = NSApplication.shared; app.setActivationPolicy(.accessory)
        DispatchQueue.main.async { MainActor.assumeIsolated { run() }; exit(failures == 0 ? 0 : 1) }
        app.run()
    }
}
