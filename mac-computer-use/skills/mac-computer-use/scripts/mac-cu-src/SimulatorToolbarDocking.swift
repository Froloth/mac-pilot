import AppKit

/// Layout belongs to one UDID. No view, panel, or input state is shared between devices.
struct SimulatorToolbarLayout: Codable {
    var version = 1, attached = true, leftSide = false
    var toolbarFrame: CGRect?, deviceFrame: CGRect?, detached: [String: CGRect] = [:]
}

func simulatorRestoredPanelFrame(_ frame: CGRect, screens: [CGRect], fallback: CGRect) -> CGRect {
    guard frame.origin.x.isFinite, frame.origin.y.isFinite, frame.width.isFinite, frame.height.isFinite,
          frame.width >= 80, frame.height >= 40 else { return fallback }
    func score(_ r: CGRect) -> CGFloat {
        let h = frame.intersection(r)
        return h.isNull ? -hypot(frame.midX - r.midX, frame.midY - r.midY) : h.width * h.height + 1
    }
    guard let screen = screens.max(by: { score($0) < score($1) }) else { return fallback }
    return simulatorConstrainedFrame(frame, to: screen)
}

func simulatorToolbarSnapSide(_ toolbar: CGRect, device: CGRect, distance: CGFloat = 32) -> Bool? {
    guard min(toolbar.maxY, device.maxY) - max(toolbar.minY, device.minY) >= min(60, min(toolbar.height, device.height) / 2)
    else { return nil }
    let right = abs(toolbar.minX - device.maxX - 12), left = abs(toolbar.maxX - device.minX + 12)
    return min(left, right) <= distance ? left < right : nil
}

final class SimulatorToolbarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false; isOpaque = false; backgroundColor = .clear; hasShadow = true
        hidesOnDeactivate = false; isFloatingPanel = false; becomesKeyOnlyIfNeeded = false
        level = .normal; isMovable = false; collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }
}

final class SimulatorToolbarGrip: SimulatorDragGrip {
    let label = simulatorLabel("", size: 12, weight: .semibold), menuButton = NSButton()
    var menuBuilder: () -> NSMenu = { NSMenu() }
    var onBegin: (CGPoint) -> Void = { _ in }, onDrag: (CGPoint) -> Void = { _ in }, onEnd: () -> Void = {}
    private var start: CGPoint?, thresholdMet = false
    init(title: String) {
        super.init(frame: .zero)
        label.stringValue = "⠿  " + title; label.textColor = .labelColor; label.lineBreakMode = .byTruncatingMiddle
        menuButton.image = simulatorSym("ellipsis.circle", size: 18)
        menuButton.isBordered = false; menuButton.target = self; menuButton.action = #selector(openMenu)
        menuButton.setAccessibilityLabel(title + " · 배치 메뉴"); menuButton.toolTip = "분리 · 재결합 · 기본 배치"
        addSubview(label); addSubview(menuButton); setAccessibilityElement(false)
        label.setAccessibilityLabel(title + " · 드래그로 이동, 툴바 위에 놓아 재결합")
        toolTip = "손잡이 드래그로 이동 · 도킹 대상이 강조되면 놓아 결합"
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        label.frame = CGRect(x: 12, y: 9, width: max(0, bounds.width - 56), height: 20)
        menuButton.frame = CGRect(x: bounds.width - 42, y: 1, width: 40, height: 36)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? (menuButton.frame.contains(local) ? menuButton : self) : nil
    }
    override func mouseDown(with event: NSEvent) { start = NSEvent.mouseLocation; thresholdMet = false }
    override func mouseDragged(with event: NSEvent) {
        guard let s = start else { return }
        let p = NSEvent.mouseLocation
        if !thresholdMet { guard hypot(p.x - s.x, p.y - s.y) >= 4 else { return }; thresholdMet = true; onBegin(s) }
        onDrag(p)
    }
    override func cancelDrag() { let active = thresholdMet; thresholdMet = false; start = nil; if active { onEnd() } }
    @objc private func openMenu() { menuBuilder().popUp(positioning: nil, at: CGPoint(x: 0, y: bounds.minY), in: self) }
}

final class SimulatorToolbarModuleView: NSView {
    let key: String, title: String, grip: SimulatorToolbarGrip, content: NSView, contentHeight: CGFloat
    private let header: SimulatorGlassView
    var totalHeight: CGFloat { contentHeight + 44 }
    init(key: String, title: String, content: NSView, height: CGFloat) {
        self.key = key; self.title = title; self.content = content; contentHeight = height
        grip = SimulatorToolbarGrip(title: title); header = SimulatorGlassView(content: grip)
        super.init(frame: .zero); header.cornerRadius = 14; addSubview(header); addSubview(content)
        setAccessibilityElement(false); setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        header.frame = CGRect(x: 0, y: bounds.height - 38, width: bounds.width, height: 38)
        content.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - 44))
        content.layoutSubtreeIfNeeded()
    }
}

private final class SimulatorToolbarCanvas: NSView {
    var arrange: (CGRect) -> Void = { _ in }; override func layout() { super.layout(); arrange(bounds) }
}

/// Moves the existing chrome and toolbox views into one sidebar or individual panels.
final class SimulatorToolbarDocking: NSObject, NSWindowDelegate {
    let ownerID: String, toolbar = SimulatorToolbarPanel(), toolbarGrip: SimulatorToolbarGrip
    private(set) var modules: [SimulatorToolbarModuleView] = [], panels: [String: SimulatorToolbarPanel] = [:]
    private(set) var placement = SimulatorToolbarLayout()
    private let deviceName: String, defaults: UserDefaults, tools: SimulatorToolboxView, compactControls: Bool
    private let root = SimulatorToolbarCanvas(), backdrop: SimulatorGlassView, scroll = NSScrollView(), document = NSView()
    private weak var device: NSWindow?
    private var draggingKey: String?, dragOrigin = CGPoint.zero, dragStart = CGPoint.zero
    private var dockCandidate: Bool?, moduleCandidate = false, arranging = false
    private var suspended = true, focused = false, advancedVisible = false, closed = false, configuring = true
    var onInputCleanup: () -> Void = {}, onDeviceMenu: () -> NSMenu = { NSMenu() }
    var onSettings: (() -> Void)?, onStateChange: () -> Void = {}

    private var allPanels: [SimulatorToolbarPanel] { [toolbar] + Array(panels.values) }
    private var storageKey: String { (compactControls ? "simulatorInspectionLayout.v1." : "simulatorToolbarLayout.v1.") + ownerID }
    var panelWindowNumbers: Set<Int> { Set(allPanels.filter(\.isVisible).map(\.windowNumber)) }
    var opaqueWindowShapes: [Int: [CGRect]] {
        var shapes: [Int: [CGRect]] = [:]
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        for p in allPanels where p.isVisible {
            guard opaque else { shapes[p.windowNumber] = []; continue }
            if p === toolbar { shapes[p.windowNumber] = [p.frame] }
            else if let m = p.contentView as? SimulatorToolbarModuleView {
                var frames = m.subviews.filter { $0 is SimulatorGlassView }.map { p.convertToScreen($0.convert($0.bounds, to: nil)) }
                if m.content === tools { frames += tools.clippedGlassFrames.map { p.convertToScreen(tools.convert($0, to: nil)) } }
                shapes[p.windowNumber] = frames
            }
        }
        return shapes
    }

    init(ownerID: String, name: String, device: NSWindow, chrome: SimulatorDeviceChrome,
         tools: SimulatorToolboxView, defaults: UserDefaults = .standard, compactControls: Bool = false) {
        self.compactControls = compactControls; self.ownerID = ownerID; deviceName = name
        self.device = device; self.tools = tools; self.defaults = defaults
        let panelTitle = name + (compactControls ? " · 검사 도구" : " · 메인 도구")
        toolbarGrip = SimulatorToolbarGrip(title: panelTitle); backdrop = SimulatorGlassView(content: root)
        super.init()
        if compactControls { backdrop.usesGlass = false } else { chrome.enableFloatingModules() }
        tools.removeFromSuperview(); tools.setFloatingPresentation(false)
        modules = compactControls
            ? [.init(key: "advanced", title: "검사 도구", content: tools, height: simulatorToolboxHeight)]
            : [.init(key: "information", title: "기기 정보", content: chrome.information, height: 58),
               .init(key: "basic", title: "기본 조작", content: chrome.controls, height: 64),
               .init(key: "input", title: "보조 입력", content: chrome.rail, height: 64),
               .init(key: "fold", title: "접기", content: chrome.folding, height: 130),
               .init(key: "advanced", title: "고급 도구", content: tools, height: simulatorToolboxHeight),
               .init(key: "status", title: "상태와 응답", content: chrome.activity, height: 62)]
        toolbar.title = panelTitle; toolbar.contentView = backdrop; toolbar.delegate = self
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.documentView = document
        root.addSubview(toolbarGrip); root.addSubview(scroll); root.arrange = { [weak self] in self?.arrangeRoot($0) }
        toolbarGrip.menuBuilder = { [weak self] in self?.menu() ?? NSMenu() }; configure(grip: toolbarGrip, key: nil)
        for m in modules {
            if compactControls { m.subviews.compactMap { $0 as? SimulatorGlassView }.forEach { $0.usesGlass = false } }
            m.grip.label.stringValue = "⠿  \(m.title) · \(name)"
            m.grip.label.setAccessibilityLabel("\(name) · \(m.title) · 드래그로 분리 또는 재결합")
            m.grip.menuBuilder = { [weak self, weak m] in self?.menu(module: m?.key) ?? NSMenu() }
            configure(grip: m.grip, key: m.key)
        }
        if let data = defaults.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode(SimulatorToolbarLayout.self, from: data), saved.version == 1 { placement = saved }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        let vis = device.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let initH = min(780, vis.height - 24)
        let initial = CGRect(x: device.frame.maxX + 12, y: device.frame.maxY - initH, width: 388, height: initH)
        toolbar.setFrame(restored(placement.toolbarFrame ?? initial, fallback: simulatorConstrainedFrame(initial, to: vis)), display: false)
        for key in Array(placement.detached.keys) where modules.contains(where: { $0.key == key }) { detach(key, save: false) }
        rebuild(); if placement.attached { followDevice() }; configuring = false
        scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, document.bounds.height - scroll.contentSize.height)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func restored(_ frame: CGRect, fallback: CGRect) -> CGRect {
        simulatorRestoredPanelFrame(frame, screens: NSScreen.screens.map(\.visibleFrame), fallback: fallback)
    }
    private func cleanup() { onInputCleanup(); allPanels.forEach { $0.makeFirstResponder(nil) }; tools.report.close() }
    func restoreDeviceFrame() {
        guard let device, let frame = placement.deviceFrame else { return }
        device.setFrame(restored(frame, fallback: device.frame), display: false); if placement.attached { followDevice() }
    }
    private func configure(grip: SimulatorToolbarGrip, key: String?) {
        grip.onBegin = { [weak self] pt in
            guard let self, !self.closed else { return }
            self.cleanup(); self.draggingKey = key ?? "toolbar"; self.dragStart = pt
            if let key { self.detach(key, save: false) } else { self.placement.attached = false }
            self.dragOrigin = (key.flatMap { self.panels[$0] } ?? self.toolbar).frame.origin
        }
        grip.onDrag = { [weak self] in self?.drag(to: $0) }; grip.onEnd = { [weak self] in self?.finishDrag() }
    }
    private func drag(to pt: CGPoint) {
        guard let key = draggingKey, let panel = key == "toolbar" ? toolbar : panels[key] else { return }
        panel.setFrameOrigin(CGPoint(x: dragOrigin.x + pt.x - dragStart.x, y: dragOrigin.y + pt.y - dragStart.y))
        if key == "toolbar", let device {
            dockCandidate = simulatorToolbarSnapSide(toolbar.frame, device: device.frame)
            backdrop.tint = dockCandidate == nil ? nil : .controlAccentColor
            toolbarGrip.label.stringValue = deviceName + (dockCandidate == nil ? " · 메인 도구 · 독립 이동" : " · 놓으면 기기에 결합")
        } else {
            moduleCandidate = !focused && toolbar.frame.insetBy(dx: -28, dy: -28).contains(pt)
            backdrop.tint = moduleCandidate ? .controlAccentColor : nil
            toolbarGrip.label.stringValue = deviceName + (moduleCandidate ? " · 놓으면 메인 도구에 재결합" : " · 메인 도구")
        }
    }
    private func finishDrag() {
        guard let key = draggingKey else { return }; draggingKey = nil
        if key == "toolbar" {
            if let left = dockCandidate { placement.attached = true; placement.leftSide = left; followDevice() }
            else { toolbar.setFrame(restored(toolbar.frame, fallback: toolbar.frame), display: true) }
        } else if moduleCandidate { attach(key) }
        else if let p = panels[key] { p.setFrame(restored(p.frame, fallback: toolbar.frame), display: true) }
        dockCandidate = nil; moduleCandidate = false; backdrop.tint = nil
        toolbarGrip.label.stringValue = "⠿  \(deviceName) · 메인 도구 · " + (placement.attached ? "기기에 결합" : "독립 이동")
        save(); onStateChange()
    }
    func detach(_ key: String, save shouldSave: Bool = true) {
        guard !closed, panels[key] == nil, let m = modules.first(where: { $0.key == key }) else { return }
        cleanup()
        let oldOrigin = m.window.map { $0.convertToScreen(m.convert(m.bounds, to: nil)).origin } ?? toolbar.frame.origin
        m.removeFromSuperview(); m.isHidden = false
        let p = SimulatorToolbarPanel(); p.title = toolbar.title + " · " + m.title
        panels[key] = p; p.contentView = m; p.delegate = self
        let desired = placement.detached[key] ?? CGRect(origin: oldOrigin, size: CGSize(width: 372, height: m.totalHeight))
        p.setFrame(restored(desired, fallback: toolbar.frame), display: false)
        m.layoutSubtreeIfNeeded(); rebuild(); updateVisibility(); if shouldSave { save(); onStateChange() }
    }
    func attach(_ key: String) {
        guard let p = panels[key], let m = modules.first(where: { $0.key == key }) else { return }
        cleanup(); p.contentView = nil; p.orderOut(nil); p.delegate = nil; p.close()
        panels[key] = nil; placement.detached[key] = nil; document.addSubview(m)
        rebuild(); updateVisibility(); save(); onStateChange()
    }
    private func rebuild() {
        for m in modules where panels[m.key] == nil {
            if m.superview !== document { m.removeFromSuperview(); document.addSubview(m) }
            m.isHidden = m.key == "advanced" && !advancedVisible
        }
        root.needsLayout = true; backdrop.layoutSubtreeIfNeeded(); arrangeRoot(root.bounds)
    }
    private func arrangeRoot(_ b: CGRect) {
        guard !arranging else { return }; arranging = true; defer { arranging = false }
        toolbarGrip.frame = CGRect(x: 4, y: max(0, b.height - 44), width: max(0, b.width - 8), height: 40)
        scroll.frame = CGRect(x: 8, y: 8, width: max(0, b.width - 16), height: max(0, b.height - 56))
        let visible = modules.filter { panels[$0.key] == nil && !$0.isHidden }
        let docH = max(visible.reduce(CGFloat(8)) { $0 + $1.totalHeight + 12 }, scroll.contentSize.height)
        document.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: docH)
        var top = document.bounds.height - 4
        for m in visible {
            m.frame = CGRect(x: 4, y: top - m.totalHeight, width: max(1, document.bounds.width - 8), height: m.totalHeight)
            top = m.frame.minY - 12; m.layoutSubtreeIfNeeded()
        }
    }
    func showStatusResponse() {
        if compactControls { setAdvancedVisible(true); resume(); tools.showResponse(from: toolbarGrip); return }
        guard let m = modules.first(where: { $0.key == "status" }) else { return }
        resume(); if panels["status"] == nil { document.scrollToVisible(m.frame) }; tools.showResponse(from: m.content)
    }
    func setAdvancedVisible(_ visible: Bool) {
        cleanup(); advancedVisible = visible; tools.setFloatingPresentation(visible && !focused && !suspended)
        rebuild(); updateVisibility()
        if visible, let m = modules.first(where: { $0.key == "advanced" }), panels["advanced"] == nil {
            document.scrollToVisible(m.frame)
        }
    }
    func setFocused(_ value: Bool) { cleanup(); focused = value; if value { cancelDrags() }; updateVisibility() }
    func resume() { guard !closed else { return }; suspended = false; updateVisibility() }
    func suspend() { cleanup(); suspended = true; cancelDrags(); updateVisibility() }
    private func updateVisibility() {
        let vis = !closed && !suspended && !focused && device?.isVisible == true
            && device?.isMiniaturized != true && (!compactControls || advancedVisible)
        vis ? toolbar.orderFront(nil) : toolbar.orderOut(nil)
        for (key, p) in panels { (vis && (key != "advanced" || advancedVisible)) ? p.orderFront(nil) : p.orderOut(nil) }
        tools.setFloatingPresentation(vis && advancedVisible)
    }
    func deviceDidMove() {
        guard device != nil else { return }
        if placement.attached && draggingKey != "toolbar" { followDevice() }
        if draggingKey == nil { save() }
    }
    private func followDevice() {
        guard let device else { return }
        let x = placement.leftSide ? device.frame.minX - toolbar.frame.width - 12 : device.frame.maxX + 12
        var frame = CGRect(origin: CGPoint(x: x, y: device.frame.maxY - toolbar.frame.height), size: toolbar.frame.size)
        if let screen = device.screen?.visibleFrame {
            let oppX = placement.leftSide ? device.frame.maxX + 12 : device.frame.minX - toolbar.frame.width - 12
            if !screen.contains(frame), screen.contains(CGRect(x: oppX, y: frame.minY, width: frame.width, height: frame.height)) {
                frame.origin.x = oppX; placement.leftSide.toggle()
            }
            frame = simulatorConstrainedFrame(frame, to: screen)
        }
        toolbar.setFrame(frame, display: true)
    }
    func resetLayout() {
        cleanup(); cancelDrags(); Array(panels.keys).forEach { attach($0) }; placement = SimulatorToolbarLayout()
        if let s = device?.screen?.visibleFrame {
            toolbar.setContentSize(CGSize(width: min(388, s.width), height: min(780, s.height - 24)))
        }
        followDevice(); rebuild(); updateVisibility(); save(); onStateChange()
    }
    private func save() {
        guard !closed, !configuring else { return }
        placement.toolbarFrame = toolbar.frame; placement.deviceFrame = device?.frame; placement.detached = panels.mapValues(\.frame)
        if let data = try? JSONEncoder().encode(placement) { defaults.set(data, forKey: storageKey) }
    }
    func close() {
        guard !closed else { return }; cleanup(); cancelDrags(); save(); closed = true
        allPanels.forEach { $0.delegate = nil; $0.orderOut(nil); $0.close() }; panels.removeAll()
    }
    private func cancelDrags() {
        toolbarGrip.cancelDrag(); modules.forEach { $0.grip.cancelDrag() }
        draggingKey = nil; dockCandidate = nil; moduleCandidate = false; backdrop.tint = nil
    }
    @objc private func screensChanged() {
        guard !closed else { return }; if draggingKey != nil { cancelDrags() }
        allPanels.forEach { $0.setFrame(restored($0.frame, fallback: $0.frame), display: true) }
        if placement.attached { followDevice() }; rebuild(); save()
    }
    func windowDidResignKey(_ n: Notification) { onInputCleanup(); if draggingKey != nil { cancelDrags() } }
    func windowDidMove(_ n: Notification) { if draggingKey == nil { save() } }
    func windowDidResize(_ n: Notification) { rebuild() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let key = panels.first(where: { $0.value === sender })?.key { attach(key) } else { suspend() }
        return false
    }
    func menu(module key: String? = nil, includeDeviceMenu: Bool = true) -> NSMenu {
        let menu = NSMenu(title: "도구 배치")
        let toggle: (String) -> () -> Void = { [weak self] k in
            { guard let self else { return }; if self.panels[k] == nil { self.detach(k) } else { self.attach(k) } }
        }
        if let key, let m = modules.first(where: { $0.key == key }) {
            let suffix = panels[key] == nil ? " · 독립 패널로 분리" : " · 메인 도구에 재결합"
            simulatorAddMenuItem(menu, m.title + suffix, toggle(key)); menu.addItem(.separator())
        }
        for (title, attached) in [("메인 도구를 기기에 결합", true), ("메인 도구를 독립 이동", false)] {
            simulatorAddMenuItem(menu, title, state: placement.attached == attached) { [weak self] in
                guard let self else { return }
                self.cleanup(); self.placement.attached = attached
                if attached { self.followDevice() }
                self.save(); self.onStateChange()
            }
        }
        for m in modules { simulatorAddMenuItem(menu, m.title + (panels[m.key] == nil ? " · 분리" : " · 재결합"), toggle(m.key)) }
        menu.addItem(.separator()); simulatorAddMenuItem(menu, "기본 배치") { [weak self] in self?.resetLayout() }
        if onSettings != nil { simulatorAddMenuItem(menu, "판단 API 설정…") { [weak self] in self?.onSettings?() } }
        if includeDeviceMenu {
            let item = NSMenuItem(title: "기기 메뉴", action: nil, keyEquivalent: ""); item.submenu = onDeviceMenu(); menu.addItem(item)
        }
        return menu
    }
}
