import AppKit

/// Borderless LCDs still participate in activation, key delivery, Dock restore and window cycling.
final class SimulatorDeviceWindow: NSWindow {
    var interactiveMove = false
    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        isMovable = true; isMovableByWindowBackground = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect {
        interactiveMove ? r : super.constrainFrameRect(r, to: screen)
    }
}

/// Shared base class for move, resize, and docked toolbar drag grips.
class SimulatorDragGrip: NSView {
    var onManipulate: () -> Void = {}, onEndManipulate: () -> Void = {}
    var dragCursor: NSCursor { .openHand }
    fileprivate var dragActive = false
    fileprivate weak var dragWindow: NSWindow?
    private var cursorPushed = false
    override func resetCursorRects() { addCursorRect(bounds, cursor: dragCursor) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseUp(with event: NSEvent) { cancelDrag() }
    override func viewWillMove(toWindow w: NSWindow?) {
        if dragActive && w !== dragWindow { cancelDrag() }
        super.viewWillMove(toWindow: w)
    }
    func beginWindowDrag(_ w: NSWindow, pushClosedHand: Bool = false, prepare: () -> Void) {
        cancelDrag(); dragWindow = w; dragActive = true; prepare(); onManipulate(); w.makeKeyAndOrderFront(nil)
        if dragActive && pushClosedHand { NSCursor.closedHand.push(); cursorPushed = true }
    }
    func didCancelDrag(window: NSWindow?) {}
    func cancelDrag() {
        guard dragActive else { return }
        dragActive = false; didCancelDrag(window: dragWindow); dragWindow = nil
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
        onEndManipulate()
    }
}

final class SimulatorMoveGrip: SimulatorDragGrip {
    let label = simulatorLabel("", size: 12, weight: .semibold)
    private let movement = NSImageView()
    private var start: (point: CGPoint, origin: CGPoint)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        label.lineBreakMode = .byTruncatingMiddle
        movement.image = NSImage(systemSymbolName: "arrow.up.and.down.and.arrow.left.and.right", accessibilityDescription: nil)
        movement.contentTintColor = .labelColor; movement.setAccessibilityElement(false)
        addSubview(label); addSubview(movement); toolTip = "기기 이동 · 드래그"
        setAccessibilityElement(true); setAccessibilityRole(.handle); setAccessibilityLabel("기기 이동 손잡이")
        setAccessibilityHelp("드래그로 창 이동. 기기 메뉴에서 크기와 위치를 조절할 수 있습니다.")
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let y = (bounds.height - 20) / 2
        movement.frame = CGRect(x: 12, y: y, width: 20, height: 20)
        label.frame = CGRect(x: 42, y: y, width: max(0, bounds.width - 48), height: 20)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(convert(point, from: superview)) ? self : nil }
    override func mouseDown(with event: NSEvent) {
        guard let w = window else { return }
        beginWindowDrag(w, pushClosedHand: true) {
            self.start = (w.convertPoint(toScreen: event.locationInWindow), w.frame.origin)
            (w as? SimulatorDeviceWindow)?.interactiveMove = true; w.isMovable = true
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let w = dragWindow, w === window, let s = start else { return }
        let p = w.convertPoint(toScreen: event.locationInWindow)
        w.setFrameOrigin(CGPoint(x: s.origin.x + p.x - s.point.x, y: s.origin.y + p.y - s.point.y))
    }
    override func didCancelDrag(window: NSWindow?) { start = nil; (window as? SimulatorDeviceWindow)?.interactiveMove = false }
}

final class SimulatorResizeGrip: SimulatorDragGrip {
    private var start: (point: CGPoint, frame: CGRect)?
    override var dragCursor: NSCursor { .crosshair }
    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true; layer?.cornerRadius = 12
        toolTip = "기기 크기 조절 · 드래그 (기기 메뉴에서도 조절 가능)"
        setAccessibilityElement(true); setAccessibilityRole(.handle); setAccessibilityLabel("기기 크기 조절")
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let ws = NSWorkspace.shared
        NSColor.controlBackgroundColor.withAlphaComponent(ws.accessibilityDisplayShouldReduceTransparency ? 1 : 0.82).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 12, yRadius: 12).fill()
        NSColor.labelColor.setStroke()
        let path = NSBezierPath()
        path.lineWidth = ws.accessibilityDisplayShouldIncreaseContrast ? 2.5 : 2; path.lineCapStyle = .round
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        for seg: [(CGFloat, CGFloat)] in [[(-6, -6), (6, 6)], [(0, 6), (6, 6), (6, 0)], [(-6, 0), (-6, -6), (0, -6)]] {
            path.move(to: CGPoint(x: c.x + seg[0].0, y: c.y + seg[0].1))
            for pt in seg.dropFirst() { path.line(to: CGPoint(x: c.x + pt.0, y: c.y + pt.1)) }
        }
        path.stroke()
    }
    override func mouseDown(with event: NSEvent) {
        guard let w = window else { return }
        beginWindowDrag(w) { self.start = (NSEvent.mouseLocation, w.frame) }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let w = window, let s = start else { return }
        let cur = NSEvent.mouseLocation
        let sz = CGSize(width: max(w.contentMinSize.width, s.frame.width + cur.x - s.point.x),
                        height: max(w.contentMinSize.height, s.frame.height - cur.y + s.point.y))
        let f = CGRect(x: s.frame.minX, y: s.frame.maxY - sz.height, width: sz.width, height: sz.height)
        w.setFrame(simulatorConstrainedFrame(f, to: w.screen?.visibleFrame ?? f), display: true)
    }
    override func didCancelDrag(window: NSWindow?) { start = nil }
}

final class SimulatorToolbarButton: NSButton {
    override var acceptsFirstResponder: Bool { isEnabled }
    override func keyDown(with event: NSEvent) {
        if [123, 124, 125, 126, 115, 119].contains(event.keyCode), let parent = superview {
            let peers = parent.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden && $0.isEnabled }
            guard let i = peers.firstIndex(of: self), !peers.isEmpty else { return }
            let next = event.keyCode == 115 ? 0 : event.keyCode == 119 ? peers.count - 1
                : (i + ([124, 125].contains(event.keyCode) ? 1 : peers.count - 1)) % peers.count
            peers[next].scrollToVisible(peers[next].bounds); window?.makeFirstResponder(peers[next]); return
        }
        if event.keyCode == 36 { performClick(nil); return }
        super.keyDown(with: event)
    }
}

private final class SimulatorToolbarColumn: NSView { override var isFlipped: Bool { true } }
final class SimulatorMenuCommand: NSObject {
    let perform: () -> Void
    init(_ perform: @escaping () -> Void) { self.perform = perform }
    @objc func invoke() { perform() }
}

@discardableResult
func simulatorAddMenuItem(_ menu: NSMenu, _ title: String, enabled: Bool = true, state: Bool = false,
                          at index: Int? = nil, _ work: @escaping () -> Void) -> NSMenuItem {
    let cmd = SimulatorMenuCommand(work)
    let item = NSMenuItem(title: title, action: #selector(SimulatorMenuCommand.invoke), keyEquivalent: "")
    item.target = cmd; item.representedObject = cmd; item.isEnabled = enabled; item.state = state ? .on : .off
    if let index { menu.insertItem(item, at: index) } else { menu.addItem(item) }
    return item
}

/// The right action column and bottom task row are sibling surfaces outside the LCD.
final class SimulatorDeviceChrome: NSObject, NSPopoverDelegate, NSTextFieldDelegate {
    let grip = SimulatorMoveGrip(), resize = SimulatorResizeGrip(), angle = SimulatorHingeSlider(frame: .zero)
    let handle = SimulatorGlassView(content: NSView()), controls = SimulatorGlassView(content: NSView())
    let rail = SimulatorGlassView(content: NSView()), folding = SimulatorGlassView(content: NSView())
    let information = SimulatorGlassView(content: NSView(), interactive: false)
    let activity = SimulatorGlassView(content: NSView(), interactive: false)
    private(set) var usesFloatingModules = false

    private let menuButton = SimulatorToolbarButton(), fold = SimulatorToolbarButton()
    private var primary: [NSButton] = [], auxiliary: [NSButton] = [], formActions: [NSButton] = []
    private var sizeChoices: [NSButton] = [], viewChecks: [NSButton] = []
    private let angleLabel = NSTextField(labelWithString: "실제 각도 읽는 중…")
    private let draftLabel = simulatorLabel("눈금 클릭 · 드래그로 세부 조절")
    private let feedback = simulatorLabel("", size: 11, weight: .medium), scaleLabel = simulatorLabel("")
    private let inputStatus = simulatorLabel("전송할 내용을 입력하세요", wrapping: true)
    private let locationStatus = simulatorLabel("입력한 좌표는 전송 전 초안입니다", wrapping: true)
    private let textDraft = NSTextField(string: ""), keyDraft = NSTextField(string: "")
    private let latitude = NSTextField(string: ""), longitude = NSTextField(string: "")
    private let rightScroll = NSScrollView(), rightDocument = SimulatorToolbarColumn()
    private let bottomScroll = NSScrollView(), bottomDocument = NSView()
    private let hinge = NSPopover(), input = NSPopover(), location = NSPopover()
    private let environmentPopover = NSPopover(), viewPopover = NSPopover()
    private weak var reportPopover: NSPopover?, activePopover: NSPopover?
    private var popoverOpeners: [ObjectIdentifier: NSView] = [:], handlers: [ObjectIdentifier: () -> Void] = [:], escapeMonitor: Any?
    private let keyboardCheck = NSButton(checkboxWithTitle: "Mac 키보드를 기기로 전달", target: nil, action: nil)
    private let appearance = NSSegmentedControl(labels: ["라이트", "다크"], trackingMode: .selectOne, target: nil, action: nil)
    private let contrast = NSButton(checkboxWithTitle: "대비 높이기", target: nil, action: nil)
    private var environmentRetry: NSButton!
    private var environmentStates: [String: SimulatorSettingState] = [:], environmentLabels: [String: NSTextField] = [:]
    private let sizeValues = ["small", "large", "extra-large", "accessibility-large"]
    private var foldable = false, connected = false, watch = false, name = "Simulator"
    private var rotationCommandActive = false, angleFailed = false, feedbackFailed = false
    private var busy = false, hostBusy = false, recording = false
    private var confirmedOrientation: String?, requestedAngle: Double?, angleDeadline: DispatchWorkItem?

    var focused = false, displayScale = 100.0, toolsVisible = false, touchesVisible = true, keyboardEnabled = true
    var presentationSuppressed = false { didSet { updateControls() } }
    var visibleActionCount: Int { primary.filter { !$0.isHidden }.count }
    var hasOpenPopover: Bool { activePopover?.isShown == true }
    var onReadEnvironment: () -> Void = {}, currentDisplayScale: () -> Double = { 100 }
    var onViewAction: (String, Int) -> Void = { _, _ in }, onRun: ([String: Any]) -> Void = { _ in }
    var onMenu: () -> NSMenu = { NSMenu() }, onTools: () -> Void = {}, onKeyboard: () -> Void = {}
    var onTouches: () -> Void = {}, onResponse: (NSView) -> Void = { _ in }, onHost: (String, String) -> Void = { _, _ in }
    var onRecord: () -> Void = {}, onManage: () -> Void = {}, onCleanup: () -> Void = {}

    private var unavailable: Bool { busy || hostBusy || !connected || presentationSuppressed }
    private var allPopovers: [NSPopover] { [hinge, input, location, environmentPopover, viewPopover] + [reportPopover].compactMap { $0 } }

    override init() {
        super.init()
        handle.content.addSubview(grip)
        configure(menuButton, "기기 메뉴", "ellipsis.circle") { [weak self] in self?.openMenu() }
        menuButton.title = ""; handle.content.addSubview(menuButton)
        handle.layoutContent = { [weak self] b in
            self?.grip.frame = CGRect(x: 0, y: 0, width: max(0, b.width - 44), height: b.height)
            self?.menuButton.frame = CGRect(x: b.width - 44, y: 0, width: 44, height: b.height)
        }
        configure(fold, "접기", "rectangle.split.2x1", activeOnly: true) { [weak self] in
            guard let self, self.foldable else { return }
            self.present(self.hinge, from: self.fold, first: self.angle, edge: .minX)
        }
        primary = [
            make("홈", "house") { [weak self] in self?.run(["action": "button", "button": "home"]) },
            make("회전", "rotate.right") { [weak self] in self?.rotate() },
            fold,
            make("캡처", "camera") { [weak self] in self?.run(["action": "screenshot"]) },
            make("녹화", "record.circle") { [weak self] in self?.closePopovers(); self?.onCleanup(); self?.onRecord() },
            make("잠금", "lock") { [weak self] in self?.run(["action": "button", "button": "lock"]) },
            make("더보기", "ellipsis") { [weak self] in if let self { self.pop(self.moreMenu(), from: self.primary[6]) } }
        ]
        setupScroll(rightScroll, document: rightDocument, vertical: true, in: controls.content)
        primary.forEach { $0.imagePosition = .imageOnly; rightDocument.addSubview($0) }
        controls.content.setAccessibilityRole(.toolbar); controls.setAccessibilityLabel("기기 동작 툴바")
        controls.layoutContent = { [weak self] b in
            guard let self else { return }
            let visible = self.primary.filter { !$0.isHidden }, total = CGFloat(visible.count) * 44
            self.rightScroll.frame = b.insetBy(dx: 2, dy: 4)
            self.rightScroll.hasVerticalScroller = total > self.rightScroll.bounds.height
            self.rightDocument.frame = CGRect(x: 0, y: 0, width: max(1, b.width - 4), height: total)
            self.rightScroll.tile(); self.rightDocument.frame.size.width = self.rightScroll.contentSize.width
            for (i, btn) in visible.enumerated() {
                btn.frame = CGRect(x: 4, y: CGFloat(i) * 44, width: self.rightDocument.bounds.width - 8, height: 44)
            }
        }
        auxiliary = [
            make("입력⌄", "keyboard", activeOnly: true) { [weak self] in
                if let self { self.present(self.input, from: self.auxiliary[0], first: self.textDraft) }
            },
            make("터치 ✓", "hand.point.up.left") { [weak self] in self?.onTouches() },
            make("환경⌄", "slider.horizontal.3", activeOnly: true) { [weak self] in
                guard let self else { return }
                let opening = !self.environmentPopover.isShown
                self.present(self.environmentPopover, from: self.auxiliary[2], first: self.appearance)
                if opening { self.onReadEnvironment() }
            },
            make("위치⌄", "location", activeOnly: true) { [weak self] in
                if let self { self.present(self.location, from: self.auxiliary[3], first: self.latitude) }
            },
            make("검사⌄", "viewfinder") { [weak self] in self?.closePopovers(); self?.onCleanup(); self?.onTools() },
            make("보기⌄", "macwindow") { [weak self] in
                guard let self else { return }
                self.displayScale = self.currentDisplayScale(); self.updateControls()
                self.present(self.viewPopover, from: self.auxiliary[5], first: self.viewChecks[0])
            }
        ]
        auxiliary[1].setButtonType(.toggle); auxiliary[1].alternateImage = auxiliary[1].image; auxiliary[1].alternateTitle = ""
        setupScroll(bottomScroll, document: bottomDocument, vertical: false, in: rail.content)
        bottomScroll.horizontalScrollElasticity = .allowed
        auxiliary.forEach { $0.imagePosition = .imageOnly; bottomDocument.addSubview($0) }
        feedback.lineBreakMode = .byTruncatingMiddle
        feedback.setAccessibilityLabel("시뮬레이터 조작 결과"); feedback.isHidden = true; rail.content.addSubview(feedback)
        rail.content.setAccessibilityRole(.toolbar); rail.setAccessibilityLabel("시뮬레이터 작업 툴바")
        rail.layoutContent = { [weak self] b in
            guard let self else { return }
            let needs = b.width - 8 < 264; self.bottomScroll.hasHorizontalScroller = needs
            let scroller: CGFloat = needs && self.bottomScroll.scrollerStyle == .legacy
                ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
            let barRect = CGRect(x: 4, y: 4, width: max(0, b.width - 8), height: 44 + scroller)
            self.bottomScroll.frame = self.rail.content.backingAlignedRect(barRect, options: .alignAllEdgesNearest)
            self.bottomScroll.tile(); let oldX = self.bottomScroll.contentView.bounds.origin.x
            self.bottomDocument.frame = CGRect(x: 0, y: 0, width: 264, height: 44); self.bottomScroll.tile()
            for (i, btn) in self.auxiliary.enumerated() { btn.frame = CGRect(x: CGFloat(i) * 44, y: 0, width: 44, height: 44) }
            let maxX = max(0, 264 - self.bottomScroll.contentSize.width)
            self.bottomScroll.contentView.scroll(to: CGPoint(x: min(max(0, oldX), maxX), y: 0))
            self.bottomScroll.reflectScrolledClipView(self.bottomScroll.contentView)
        }
        configurePopovers()
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.keyCode == 53, let p = self?.activePopover, p.isShown,
                  e.window === p.contentViewController?.view.window else { return e }
            p.close(); return nil
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        accessibilityChanged(); updateControls()
    }
    deinit {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        angleDeadline?.cancel(); NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func dispatch(_ sender: NSControl) { handlers[ObjectIdentifier(sender)]?() }
    private func bind(_ c: NSControl, activeOnly: Bool = false, _ work: @escaping () -> Void) {
        c.target = self; c.action = #selector(dispatch(_:))
        handlers[ObjectIdentifier(c)] = activeOnly ? { [weak self] in if self?.unavailable == false { work() } } : work
    }
    private func setupScroll(_ sv: NSScrollView, document: NSView, vertical: Bool, in host: NSView) {
        sv.drawsBackground = false; sv.autohidesScrollers = true
        sv.hasVerticalScroller = vertical; sv.hasHorizontalScroller = !vertical; sv.documentView = document; host.addSubview(sv)
    }
    private func configure(_ b: NSButton, _ title: String, _ icon: String, activeOnly: Bool = false, _ work: @escaping () -> Void) {
        b.title = title; b.image = simulatorSym(icon); b.font = .systemFont(ofSize: 11, weight: .medium); b.contentTintColor = .labelColor
        b.imagePosition = .imageAbove; b.isBordered = false; b.focusRingType = .exterior; b.toolTip = title
        b.setAccessibilityLabel(title.replacingOccurrences(of: "⌄", with: " 메뉴")); bind(b, activeOnly: activeOnly, work)
    }
    private func make(_ title: String, _ icon: String, activeOnly: Bool = false, _ work: @escaping () -> Void) -> NSButton {
        let b = SimulatorToolbarButton(); configure(b, title, icon, activeOnly: activeOnly, work); return b
    }

    func updateDevice(name: String, runtime: String, connected: Bool, foldable: Bool,
                      isWatch: Bool, rotation: String, primaryDisplay: Bool = true) {
        self.name = name; self.connected = connected; self.foldable = foldable; watch = isWatch
        grip.label.stringValue = "\(name) · \(connected ? "연결됨" : "화면 대기") · \(runtime)"
        grip.setAccessibilityValue(grip.label.stringValue); grip.toolTip = grip.label.stringValue + " · 드래그로 이동"
        fold.isHidden = !foldable || usesFloatingModules; primary[1].isHidden = isWatch
        confirmedOrientation = connected ? [
            "rot0": "portrait", "rot180": "upside-down",
            "rot90": foldable ? "landscape-left" : "landscape-right",
            "rot270": foldable ? "landscape-right" : "landscape-left",
        ][rotation] : nil
        if !connected {
            closePopovers()
            if requestedAngle != nil {
                requestedAngle = nil; angleDeadline?.cancel(); angleFailed = true
                draftLabel.stringValue = "! 연결 끊김 · 선택값 유지, 연결 후 재시도"
            }
        }
        controls.needsLayout = true; updateControls()
    }
    func updateAngle(_ degrees: Double) {
        fold.title = "접기"; fold.imagePosition = .imageOnly
        fold.setAccessibilityLabel("접기 · 실제 각도 \(Int(degrees.rounded()))도")
        angleLabel.stringValue = "확인값 \(Int(degrees.rounded()))°"
        if let req = requestedAngle, abs(req - degrees) < 0.6 {
            requestedAngle = nil; angleDeadline?.cancel(); angleDeadline = nil
            angleFailed = false; draftLabel.stringValue = "✓ 적용 확인됨"
        }
        if requestedAngle == nil && !angleFailed && !angle.isAdjusting { angle.doubleValue = degrees }
    }
    func setBusy(_ value: Bool) { busy = value; updateControls() }
    func setHostBusy(_ value: Bool) { hostBusy = value; updateControls() }
    func updateRecording(_ active: Bool, caption: String) {
        recording = active; primary[4].title = caption; primary[4].imagePosition = .imageOnly
        primary[4].image = NSImage(systemSymbolName: active ? "stop.circle.fill" : "record.circle", accessibilityDescription: nil)
        primary[4].setAccessibilityLabel(caption); primary[4].contentTintColor = active ? .systemRed : .labelColor
        primary[4].toolTip = caption; updateControls()
    }
    func showFeedback(_ message: String, failed: Bool = false) {
        feedback.stringValue = (failed ? "! " : "") + message; feedback.toolTip = message
        feedback.textColor = failed ? .systemRed : .labelColor; feedbackFailed = failed
        updateStatusButton(); NSAccessibility.post(element: primary[6], notification: .valueChanged)
    }
    private func updateStatusButton() {
        let pending = busy || hostBusy || rotationCommandActive, status = pending ? "처리 중" : feedback.stringValue
        let tint: NSColor = feedbackFailed && !pending ? .systemRed : .labelColor
        for (b, fallback, base) in [(primary[6], "ellipsis", "더보기"), (menuButton, "ellipsis.circle", "기기 메뉴")] {
            b.image = simulatorSym(pending ? "hourglass" : feedbackFailed ? "exclamationmark.circle" : fallback)
            b.contentTintColor = tint; b.toolTip = status.isEmpty ? base : base + " · " + status; b.setAccessibilityValue(status)
        }
    }
    func commandFinished(action: String, failed: Bool) {
        if action == "rotate" && failed { rotationFailed() }
        if action == "hinge" {
            angleFailed = failed
            draftLabel.stringValue = failed ? "! 적용 실패 · 선택값 유지, 다시 선택해 재시도"
                : requestedAngle == nil ? "✓ 적용 확인됨" : "실제 각도 확인 중…"
            if failed { requestedAngle = nil; angleDeadline?.cancel(); angleDeadline = nil }
        }
    }
    func updateControls() {
        let active = !unavailable
        keyboardCheck.state = keyboardEnabled ? .on : .off
        for (i, val) in [focused, toolsVisible, keyboardEnabled, touchesVisible].enumerated() where i < viewChecks.count {
            viewChecks[i].state = val ? .on : .off
        }
        scaleLabel.stringValue = "현재 크기 \(Int(displayScale.rounded()))% · 화면에 맞게 제한됨"
        for b in formActions + primary { b.isEnabled = active }
        updateEnvironmentControls()
        for b in auxiliary + [menuButton] { b.isEnabled = true }
        primary[1].isEnabled = active && !rotationCommandActive
        primary[4].isEnabled = recording || active; primary[6].isEnabled = true
        angle.isEnabled = foldable && active; for i in [0, 2, 3] { auxiliary[i].isEnabled = active }
        auxiliary[1].state = touchesVisible ? .on : .off; auxiliary[1].title = touchesVisible ? "터치 ✓" : "터치"
        auxiliary[1].imagePosition = .imageOnly; auxiliary[1].contentTintColor = touchesVisible ? .controlAccentColor : .labelColor
        auxiliary[1].toolTip = touchesVisible ? "터치 표시 끄기" : "터치 표시 켜기"
        if presentationSuppressed {
            (primary + auxiliary + [menuButton]).forEach { $0.isEnabled = false }
            angle.isEnabled = false
        }
        updateStatusButton()
    }
    func closePopovers() { activePopover = nil; allPopovers.forEach { $0.close() } }
    func focusTools() { menuButton.window?.makeFirstResponder(menuButton) }
    func presentReport(_ popover: NSPopover, from anchor: NSView, first: NSView) {
        reportPopover = popover; popover.delegate = self; present(popover, from: anchor, first: first, edge: .maxX)
    }
    @objc private func accessibilityChanged() {
        let a = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion; allPopovers.forEach { $0.animates = a }
    }
    private func present(_ popover: NSPopover, from button: NSView, first: NSView, edge: NSRectEdge = .minY) {
        if popover.isShown { popover.close(); return }
        activePopover = nil; closePopovers(); onCleanup(); popoverOpeners[ObjectIdentifier(popover)] = button; activePopover = popover
        guard let owner = button.window, !button.isHiddenOrHasHiddenAncestor else { return }
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let vis = owner.screen?.visibleFrame ?? owner.frame
        if let sv = popover.contentViewController?.view as? NSScrollView, let doc = sv.documentView {
            popover.contentSize = NSSize(width: doc.frame.width, height: min(doc.frame.height, max(100, vis.height - 40)))
            sv.contentView.scroll(to: NSPoint(x: 0, y: max(0, doc.frame.height - popover.contentSize.height)))
            sv.reflectScrolledClipView(sv.contentView)
        }
        let anchor = owner.convertToScreen(button.convert(button.bounds, to: nil))
        var pref = edge
        if edge == .minY && anchor.minY - vis.minY < popover.contentSize.height { pref = .maxY }
        if edge == .maxX && vis.maxX - anchor.maxX < popover.contentSize.width { pref = .minX }
        if edge == .minX && anchor.minX - vis.minX < popover.contentSize.width { pref = .maxX }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: pref)
        button.setAccessibilityExpanded(true); first.window?.makeFirstResponder(first)
    }
    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover,
              let opener = popoverOpeners.removeValue(forKey: ObjectIdentifier(popover)) else { return }
        opener.setAccessibilityExpanded(false)
        guard activePopover === popover else { return }; activePopover = nil
        guard NSApp.isActive, !opener.isHiddenOrHasHiddenAncestor, (opener as? NSControl)?.isEnabled != false,
              let owner = opener.window, owner.isVisible,
              NSApp.keyWindow == nil || NSApp.keyWindow === owner
                || NSApp.keyWindow === popover.contentViewController?.view.window else { return }
        owner.makeKey(); owner.makeFirstResponder(opener)
    }

    private func makePopover(_ popover: NSPopover, width: CGFloat = 300, height: CGFloat, scroll: Bool = true, _ build: (NSView) -> Void) {
        let root = NSView(frame: CGRect(x: 0, y: 0, width: width, height: height)); build(root)
        let vc = NSViewController()
        if scroll {
            let sv = NSScrollView(frame: root.bounds); sv.hasVerticalScroller = true; sv.autohidesScrollers = true
            sv.documentView = root; vc.view = sv
        } else { vc.view = root }
        popover.contentViewController = vc; popover.behavior = .transient; popover.delegate = self
    }
    private func place(_ v: NSView, _ y: CGFloat, _ h: CGFloat, in root: NSView) {
        v.frame = CGRect(x: 12, y: y, width: root.bounds.width - 24, height: h); root.addSubview(v)
    }
    private func formField(_ f: NSTextField, _ label: String, _ y: CGFloat, in root: NSView, onSubmit: (() -> Void)? = nil) {
        place(NSTextField(labelWithString: label), y + 30, 20, in: root)
        f.delegate = self; f.setAccessibilityLabel(label); place(f, y, 28, in: root)
        if let onSubmit { bind(f, onSubmit) }
    }
    private func formButton(_ title: String, _ y: CGFloat, in root: NSView, activeOnly: Bool = false, _ work: @escaping () -> Void) {
        let b = NSButton(title: title, target: nil, action: nil)
        bind(b, activeOnly: activeOnly, work); place(b, y, 30, in: root); formActions.append(b)
    }
    private func sendDraft(_ f: NSTextField, _ action: String, _ key: String, _ empty: String) {
        if !f.stringValue.isEmpty { run(["action": action, key: f.stringValue]) } else { inputFinished(empty, failed: true) }
    }

    private func configurePopovers() {
        makePopover(hinge, height: 156, scroll: false) { r in
            place(angleLabel, 124, 22, in: r); place(angle, 30, 96, in: r); place(draftLabel, 4, 26, in: r)
            angle.onDismiss = { [weak self] in self?.hinge.close() }
            angle.onPreview = { [weak self] d in self?.draftLabel.stringValue = "선택값 \(Int(d))° · 놓으면 적용" }
            angle.onCommit = { [weak self] d in
                guard let self, !self.unavailable else { return }
                self.requestedAngle = d; self.angleFailed = false
                self.draftLabel.stringValue = "\(Int(d))° 적용 중…"; self.angleDeadline?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.requestedAngle != nil else { return }
                    self.requestedAngle = nil; self.angleFailed = true
                    self.draftLabel.stringValue = "! 각도 확인 실패 · 선택값 유지"
                    self.showFeedback("접기 각도를 확인하지 못했습니다", failed: true)
                }
                self.angleDeadline = work; DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
                self.run(["action": "hinge", "degrees": d])
            }
        }
        makePopover(input, height: 348) { r in
            bind(keyboardCheck) { [weak self] in self?.onKeyboard() }; place(keyboardCheck, 306, 30, in: r)
            let sendText = { [weak self] in if let self { self.sendDraft(self.textDraft, "type", "text", "보낼 글자를 입력하세요") } }
            let sendKey = { [weak self] in if let self { self.sendDraft(self.keyDraft, "key", "key", "보낼 키 조합을 입력하세요") } }
            formField(textDraft, "기기로 보낼 글자", 248, in: r, onSubmit: sendText); formButton("텍스트 전송", 212, in: r, sendText)
            formButton("Mac 클립보드 붙여넣기…", 176, in: r, activeOnly: true) { [weak self] in self?.paste() }
            formField(keyDraft, "키 조합 · Return, cmd+a", 112, in: r, onSubmit: sendKey); formButton("키 전송", 72, in: r, sendKey)
            place(inputStatus, 8, 58, in: r)
        }
        makePopover(location, height: 268) { r in
            formField(latitude, "위도 (−90…90)", 200, in: r); formField(longitude, "경도 (−180…180)", 140, in: r)
            formButton("좌표 적용", 102, in: r, activeOnly: true) { [weak self] in self?.applyLocation() }
            formButton("위치 시뮬레이션 중지", 68, in: r, activeOnly: true) { [weak self] in self?.onHost("location-clear", "") }
            place(locationStatus, 8, 52, in: r)
        }
        makePopover(environmentPopover, width: 320, height: 400) { r in
            appearance.setAccessibilityLabel("기기 외관"); place(appearance, 354, 28, in: r)
            bind(appearance, activeOnly: true) { [weak self] in
                guard let self, self.appearance.selectedSegment >= 0 else { return }
                self.onHost("appearance", ["light", "dark"][self.appearance.selectedSegment]); self.updateEnvironmentControls()
            }
            contrast.allowsMixedState = true; place(contrast, 279, 28, in: r)
            bind(contrast, activeOnly: true) { [weak self] in
                guard let self else { return }
                let next = self.environmentStates["increase_contrast"]?.confirmed == "enabled" ? "disabled" : "enabled"
                self.onHost("increase_contrast", next); self.updateEnvironmentControls()
            }
            place(NSTextField(labelWithString: "글자 크기"), 210, 22, in: r)
            for (i, title) in ["작게", "기본", "크게", "접근성 크게"].enumerated() {
                let radio = NSButton(radioButtonWithTitle: title, target: nil, action: nil)
                bind(radio, activeOnly: true) { [weak self] in
                    if let self { self.onHost("content_size", self.sizeValues[i]); self.updateEnvironmentControls() }
                }
                place(radio, 182 - CGFloat(i) * 26, 26, in: r); sizeChoices.append(radio)
            }
            for (opt, y) in [("appearance", 313.0), ("increase_contrast", 237.0), ("content_size", 56.0)] {
                let l = simulatorLabel("확인 전", wrapping: true); place(l, y, 40, in: r); environmentLabels[opt] = l
            }
            environmentRetry = NSButton(title: "다시 확인", target: nil, action: nil); place(environmentRetry, 12, 30, in: r)
            bind(environmentRetry, activeOnly: true) { [weak self] in
                guard let self else { return }
                let failed = self.environmentStates.sorted { $0.key < $1.key }.first { $0.value.error != nil && $0.value.requested != nil }
                if let failed, let req = failed.value.requested { self.onHost(failed.key, req) } else { self.onReadEnvironment() }
            }
        }
        updateEnvironmentControls()
        makePopover(viewPopover, height: 252) { r in
            let checks = [("집중 모드", "focus"), ("검사 도구", "tools"), ("Mac 키보드를 기기로 전달", "keyboard"), ("터치 표시", "touches")]
            for (i, pair) in checks.enumerated() {
                let c = NSButton(checkboxWithTitle: pair.0, target: nil, action: nil)
                bind(c) { [weak self] in self?.onViewAction(pair.1, 0); self?.updateControls() }
                place(c, 212 - CGFloat(i) * 32, 30, in: r); viewChecks.append(c)
            }
            place(scaleLabel, 84, 22, in: r)
            let sizes = NSSegmentedControl(labels: ["50%", "75%", "100%"], trackingMode: .momentary, target: nil, action: nil)
            sizes.setAccessibilityLabel("LCD 크기 변경"); place(sizes, 50, 28, in: r)
            bind(sizes) { [weak self, weak sizes] in
                if let i = sizes?.selectedSegment, i >= 0 { self?.closePopovers(); self?.onViewAction("size", [50, 75, 100][i]) }
            }
            let center = NSButton(title: "화면 중앙으로 이동", target: nil, action: nil); place(center, 10, 30, in: r)
            bind(center) { [weak self] in self?.closePopovers(); self?.onViewAction("size", 0) }
        }
    }

    func receiveSetting(_ option: String, update: SimulatorSettingUpdate) {
        if option.hasPrefix("location") {
            if case .applying = update { locationStatus.stringValue = "위치 명령 전송 중…" }
            else if case .finished(_, let err) = update {
                locationStatus.stringValue = err.map { "! " + $0 + " · 같은 버튼으로 재시도" } ?? "✓ 명령 전달됨 · 기기의 위치 반영은 미확인"
            }
            NSAccessibility.post(element: locationStatus, notification: .valueChanged); return
        }
        environmentStates[option, default: SimulatorSettingState()].receive(update); updateEnvironmentControls()
        if let label = environmentLabels[option] { NSAccessibility.post(element: label, notification: .valueChanged) }
    }
    private func settingTitle(_ value: String) -> String {
        ["light": "라이트", "dark": "다크", "enabled": "켬", "disabled": "끔", "small": "작게", "large": "기본",
         "extra-large": "크게", "accessibility-large": "접근성 크게"][value] ?? value
    }
    private func updateEnvironmentControls() {
        for (option, label) in environmentLabels {
            let s = environmentStates[option] ?? SimulatorSettingState()
            let detail = s.pending ? " · " + (s.requested.map { settingTitle($0) + " 적용 중…" } ?? "읽는 중…")
                : s.error.map { "\n! " + $0 + (s.requested.map { " · 요청 " + settingTitle($0) } ?? "") } ?? ""
            let prefix = s.error != nil || s.pending ? "마지막 확인값 " : "확인값 "
            label.stringValue = prefix + (s.confirmed.map(settingTitle) ?? "미확인") + detail
            label.toolTip = label.stringValue
        }
        appearance.selectedSegment = ["light", "dark"].firstIndex(of: environmentStates["appearance"]?.confirmed ?? "") ?? -1
        contrast.state = environmentStates["increase_contrast"]?.confirmed.map { $0 == "enabled" ? .on : .off } ?? .mixed
        for (i, b) in sizeChoices.enumerated() {
            b.state = environmentStates["content_size"]?.confirmed == sizeValues[i] ? .on : .off; b.isEnabled = !unavailable
        }
        appearance.isEnabled = !unavailable; contrast.isEnabled = !unavailable; environmentRetry?.isEnabled = !unavailable
        let hasRetry = environmentStates.values.contains { $0.error != nil && $0.requested != nil }
        environmentRetry?.title = hasRetry ? "실패한 설정 재시도" : "다시 확인"
    }

    func inputStarted(_ title: String) { inputStatus.stringValue = title + " 전송 중…" }
    func inputFinished(_ message: String, failed: Bool) {
        inputStatus.stringValue = (failed ? "! " : "✓ ") + message + (failed ? " · 초안 유지, 다시 전송 가능" : "")
        inputStatus.toolTip = inputStatus.stringValue; NSAccessibility.post(element: inputStatus, notification: .valueChanged)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard sel == #selector(NSResponder.cancelOperation(_:)) else { return false }; activePopover?.close(); return true
    }
    private func run(_ arguments: [String: Any]) { if !unavailable { onRun(arguments) } }
    private func pop(_ menu: NSMenu, from button: NSView) {
        menu.autoenablesItems = false; closePopovers(); onCleanup()
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: button.bounds.maxY), in: button)
    }
    private func addFeedbackHeader(to menu: NSMenu, anchor: NSView, insert: Bool) {
        if !feedback.stringValue.isEmpty {
            let status = NSMenuItem(title: feedback.stringValue, action: nil, keyEquivalent: ""); status.isEnabled = false
            if insert { menu.insertItem(status, at: 0) } else { menu.addItem(status) }
        } else if insert { return }
        simulatorAddMenuItem(menu, "최근 응답…", at: insert ? 1 : nil) { [weak self, weak anchor] in
            guard let self, let anchor else { return }; self.closePopovers(); self.onCleanup(); self.onResponse(anchor)
        }
        if insert { menu.insertItem(.separator(), at: 2) } else { menu.addItem(.separator()) }
    }
    private func openMenu() { let menu = onMenu(); addFeedbackHeader(to: menu, anchor: menuButton, insert: true); pop(menu, from: menuButton) }
    private func paste() {
        let alert = NSAlert(); alert.messageText = name + "에 붙여넣을까요?"
        alert.informativeText = "Mac과 부팅된 다른 기기의 클립보드에도 전달됩니다. iOS에서 허용이 필요할 수 있습니다."
        alert.addButton(withTitle: "취소"); alert.addButton(withTitle: "붙여넣기")
        if alert.runModal() == .alertSecondButtonReturn {
            run(["action": "paste", "text": NSPasteboard.general.string(forType: .string) ?? ""])
        }
    }
    private func applyLocation() {
        guard let lat = Double(latitude.stringValue), let lon = Double(longitude.stringValue),
              lat.isFinite, lon.isFinite, (-90...90).contains(lat), (-180...180).contains(lon) else {
            locationStatus.stringValue = "! 위도 −90…90, 경도 −180…180 범위의 숫자를 입력하세요"
            let latOK = Double(latitude.stringValue).map { $0.isFinite && (-90...90).contains($0) } == true
            locationStatus.window?.makeFirstResponder(latOK ? longitude : latitude)
            showFeedback(locationStatus.stringValue, failed: true); return
        }
        onHost("location", "\(lat),\(lon)")
    }
    private func rotate() {
        guard !unavailable, !rotationCommandActive else { return }
        rotationCommandActive = true; updateControls(); run(["action": "rotate", "direction": "clockwise"])
    }
    func rotationFailed() { rotationCommandActive = false; updateControls() }
    func finishRotationFeedback(_ response: [String: Any]) {
        rotationCommandActive = false; updateControls()
        let r = (response["structuredContent"] as? [String: Any])?["rotation"] as? [String: Any]
        let target = (r?["requestedOrientation"] as? String).flatMap(SimulatorOrientation.init(rawValue:))?.title ?? ""
        let text: String
        if r?["presentationConfirmed"] as? Bool == true {
            let guest = r?["confirmationPending"] as? Bool == true ? " · 앱 방향 확인 중"
                : r?["screenConfirmed"] as? Bool == true ? " · 앱 방향 확인"
                : r?["screenOrientation"] == nil || r?["screenChanged"] as? Bool == true ? " · 앱 목표 방향 미확인" : " · 앱 방향 유지"
            text = "✓ 기기 화면 회전 · " + target + guest
        } else if r?["presentationOrientation"] != nil { text = "회전 요청 전달 · 기기 화면 표시 확인 불가" }
        else if r?["screenConfirmed"] as? Bool == true { text = "✓ 화면 회전 확인 · " + target }
        else if r?["screenOrientation"] != nil {
            let suffix = r?["screenChanged"] as? Bool == true ? " · 목표 방향 확인 불가" : " · 화면 방향 유지"
            text = "회전 요청 전달 · " + target + suffix
        } else { text = "회전 요청 전달 · 화면 방향 확인 불가" }
        showFeedback(text + (r?["assumedPortrait"] as? Bool == true ? " · 세로 기준 첫 요청" : ""))
    }
    func moreMenu() -> NSMenu {
        let menu = NSMenu(title: "기기 더보기"); addFeedbackHeader(to: menu, anchor: primary[6], insert: false)
        for (t, btn) in [("Siri", "siri"), ("측면 버튼", "side")] {
            simulatorAddMenuItem(menu, t, enabled: !unavailable) { [weak self] in self?.run(["action": "button", "button": btn]) }
        }
        if watch {
            for (t, v) in [("Crown 위로", -60.0), ("Crown 아래로", 60.0)] {
                simulatorAddMenuItem(menu, t, enabled: !unavailable) { [weak self] in self?.run(["action": "crown", "amount": v]) }
            }
        } else {
            let orientations = [("세로", "portrait"), ("가로 오른쪽", "landscape-right"),
                                ("거꾸로", "upside-down"), ("가로 왼쪽", "landscape-left")]
            for (t, v) in orientations {
                simulatorAddMenuItem(menu, t, enabled: !unavailable && !rotationCommandActive, state: confirmedOrientation == v) {
                    [weak self] in self?.run(["action": "rotate", "orientation": v])
                }
            }
        }
        menu.addItem(.separator()); simulatorAddMenuItem(menu, "시뮬레이터 관리…") { [weak self] in self?.onManage() }
        return menu
    }
    func enableFloatingModules() { usesFloatingModules = true; fold.isHidden = true }
}

func simulatorActiveCaptureData(_ items: [[String: Any]]) -> Data? {
    var first: Data?, active = false
    for item in items {
        if let text = item["text"] as? String { active = text.contains("(on:") }
        if let encoded = item["data"] as? String, let image = Data(base64Encoded: encoded) {
            if active { return image }; if first == nil { first = image }
        }
    }
    return first
}
