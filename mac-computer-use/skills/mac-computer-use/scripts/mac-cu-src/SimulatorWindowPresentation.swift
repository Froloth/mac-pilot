import AppKit

enum SimulatorWindowVisibility: String {
    case foreground = "전경", background = "배경", minimized = "최소화", hidden = "숨김", otherSpace = "다른 데스크탑"
    static func resolve(isMiniaturized: Bool, isHidden: Bool, isOnActiveSpace: Bool, isForeground: Bool) -> Self {
        isMiniaturized ? .minimized : isHidden ? .hidden : !isOnActiveSpace ? .otherSpace : isForeground ? .foreground : .background
    }
}
func simulatorWindowVisibility(_ window: NSWindow) -> SimulatorWindowVisibility {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let front = windows.first { e in
        guard e[kCGWindowLayer as String] as? Int == window.level.rawValue, (e[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              e[kCGWindowOwnerName as String] as? String != "focus-overlay",
              let f = (e[kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:)) else { return false }
        return f.width > 40 && f.height > 40
    }
    let isFG = front?[kCGWindowNumber as String] as? Int == window.windowNumber
        && (NSApp.isActive || window.styleMask.contains(.nonactivatingPanel))
    return .resolve(isMiniaturized: window.isMiniaturized, isHidden: NSApp.isHidden || !window.isVisible,
                    isOnActiveSpace: window.isOnActiveSpace, isForeground: isFG)
}

final class SimulatorPreviewClickView: NSView {
    var onOpen: () -> Void = {}, onMove: () -> Void = {}, contextMenu: (() -> NSMenu)?
    private var dragStart: (point: NSPoint, origin: NSPoint)?, dragging = false
    private weak var dragWindow: NSWindow?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool { onOpen(); return true }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }
    override func mouseUp(with event: NSEvent) { cancelDrag() }
    private func cancelDrag() { dragStart = nil; dragWindow = nil; dragging = false }
    override func mouseDown(with event: NSEvent) {
        window?.orderFrontRegardless(); cancelDrag()
        if event.clickCount == 2 { onOpen(); return }
        if let w = window { dragWindow = w; dragStart = (w.convertPoint(toScreen: event.locationInWindow), w.frame.origin) }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let w = dragWindow, w === window, let s = dragStart else { return }
        let p = w.convertPoint(toScreen: event.locationInWindow)
        if !dragging { guard hypot(p.x - s.point.x, p.y - s.point.y) > 3 else { return }; dragging = true }
        w.setFrameOrigin(NSPoint(x: s.origin.x + p.x - s.point.x, y: s.origin.y + p.y - s.point.y)); onMove()
    }
    override func viewWillMove(toWindow w: NSWindow?) { if w !== dragWindow { cancelDrag() }; super.viewWillMove(toWindow: w) }
}

private func previewMenuItem(_ title: String, action: Selector? = nil, target: AnyObject? = nil,
                             tag: Int = 0, state: NSControl.StateValue = .off, submenu: NSMenu? = nil) -> NSMenuItem {
    let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
    i.target = target; i.tag = tag; i.state = state; i.submenu = submenu
    return i
}

private final class SimulatorPreviewSettings: NSObject, NSMenuItemValidation {
    static let shared = SimulatorPreviewSettings()
    private let previews = NSHashTable<SimulatorPreviewWindow>.weakObjects(), panels = NSHashTable<NSPanel>.weakObjects()
    private let percentages = [25, 50, 75, 100], opacityKey = "simulatorPreviewOpacity", hiddenKey = "hidePreview"
    var isHidden: Bool { UserDefaults.standard.bool(forKey: hiddenKey) }
    var opacity: Double {
        let s = UserDefaults.standard.double(forKey: opacityKey)
        return percentages.map { Double($0) / 100 }.contains(s) ? s : 0.75
    }
    func register(_ preview: SimulatorPreviewWindow) { previews.add(preview); register(preview.panel) }
    func register(_ panel: NSPanel) { panels.add(panel); panel.alphaValue = opacity }
    func opacityMenu() -> NSMenu {
        let m = NSMenu(title: "불투명도")
        m.items = percentages.map {
            previewMenuItem("\($0)%", action: #selector(setOpacity(_:)), target: self, tag: $0,
                            state: Double($0) / 100 == opacity ? .on : .off)
        }
        return m
    }
    func hiddenMenuItem() -> NSMenuItem {
        previewMenuItem("프리뷰 숨김", action: #selector(toggleHidden(_:)), target: self, state: isHidden ? .on : .off)
    }
    @objc private func setOpacity(_ s: NSMenuItem) {
        guard percentages.contains(s.tag) else { return }
        UserDefaults.standard.set(Double(s.tag) / 100, forKey: opacityKey)
        panels.allObjects.forEach { $0.alphaValue = opacity }
        s.menu?.items.forEach { $0.state = $0 === s ? .on : .off }
    }
    @objc private func toggleHidden(_ s: NSMenuItem) {
        UserDefaults.standard.set(!isHidden, forKey: hiddenKey); s.state = isHidden ? .on : .off
        previews.allObjects.forEach { if isHidden { $0.hide() }; $0.changed() }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.state = (item.action == #selector(toggleHidden(_:)) ? isHidden : Double(item.tag) / 100 == opacity) ? .on : .off
        return true
    }
}

final class SimulatorPreviewWindow: NSObject, NSWindowDelegate {
    let panel: NSPanel
    private(set) var dismissed = false, manualFrame: CGRect?
    var isCollapsed = false
    private var lastLayoutFrame: CGRect?, applyingLayout = false
    private let caption = NSTextField(labelWithString: ""), captionAttributes: [NSAttributedString.Key: Any]
    private let click: SimulatorPreviewClickView, onOpen: () -> Void, onStateChange: () -> Void

    static var isHiddenByUser: Bool { SimulatorPreviewSettings.shared.isHidden }
    static func opacityMenu() -> NSMenu { SimulatorPreviewSettings.shared.opacityMenu() }
    static func hiddenMenuItem() -> NSMenuItem { SimulatorPreviewSettings.shared.hiddenMenuItem() }
    static func configureOverlay(_ panel: NSPanel) { SimulatorPreviewSettings.shared.register(panel) }
    static func makeOverlayPanel(size: NSSize = .zero, title: String) -> NSPanel {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.title = title; p.isReleasedWhenClosed = false; p.level = .floating; p.isOpaque = false; p.backgroundColor = .clear
        p.hasShadow = false; p.animationBehavior = .none; p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return p
    }

    init(title: String, screenView: NSView, onOpen: @escaping () -> Void, onStateChange: @escaping () -> Void) {
        let src = screenView.bounds.size, fit = min(240 / max(src.width, 1), 320 / max(src.height, 1))
        let size = NSSize(width: max(src.width * fit, 80), height: max(src.height * fit, 80))
        panel = Self.makeOverlayPanel(size: size, title: "프리뷰 — " + title)
        let shadow = NSShadow()
        shadow.shadowColor = .black; shadow.shadowBlurRadius = 3; shadow.shadowOffset = NSSize(width: 0, height: -1)
        captionAttributes = [.foregroundColor: NSColor.white, .shadow: shadow]
        click = SimulatorPreviewClickView(frame: NSRect(origin: .zero, size: size))
        self.onOpen = onOpen; self.onStateChange = onStateChange
        super.init()
        panel.isFloatingPanel = true; panel.becomesKeyOnlyIfNeeded = true; panel.contentMinSize = .zero; panel.delegate = self
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        screenView.frame = NSRect(x: 0, y: simulatorPreviewCaptionHeight, width: size.width,
                                  height: max(0, size.height - simulatorPreviewCaptionHeight))
        screenView.autoresizingMask = [.width, .height]
        caption.frame = NSRect(x: 0, y: 0, width: size.width, height: simulatorPreviewCaptionHeight)
        caption.autoresizingMask = [.width]; caption.alignment = .center
        caption.lineBreakMode = .byTruncatingTail; caption.font = .systemFont(ofSize: 11, weight: .medium)
        click.autoresizingMask = [.width, .height]; click.onOpen = onOpen
        click.onMove = { [weak self] in self?.recordManualPlacement() }
        click.contextMenu = { [weak self] in self?.contextMenu() ?? NSMenu() }
        click.setAccessibilityElement(true); click.setAccessibilityRole(.button)
        content.subviews = [screenView, caption]
        content.addSubview(click, positioned: .above, relativeTo: screenView)
        applyTitle(title); panel.contentView = content; SimulatorPreviewSettings.shared.register(self)
    }
    private func applyTitle(_ name: String) {
        caption.attributedStringValue = NSAttributedString(string: name, attributes: captionAttributes); caption.toolTip = name
        click.toolTip = "더블 클릭하면 \(name) 창을 전경으로 가져옵니다"
        click.setAccessibilityLabel("\(name) 창을 전경으로 가져오기"); click.setAccessibilityHelp(click.toolTip)
    }
    func setName(_ name: String) { if caption.stringValue != name { applyTitle(name) } }
    func resetManualPlacement() { manualFrame = nil }
    func resume() { dismissed = false }
    func hide() { panel.orderOut(nil) }
    func close() { panel.close() }
    func applyLayout(_ frame: CGRect) {
        applyingLayout = true; lastLayoutFrame = frame
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        lastLayoutFrame = panel.frame; if manualFrame != nil { manualFrame = panel.frame }; applyingLayout = false
    }
    func show() {
        guard !Self.isHiddenByUser else { return }; dismissed = false
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.orderFrontRegardless(); changed()
    }
    private func contextMenu() -> NSMenu {
        let m = NSMenu()
        m.items = [previewMenuItem("LCD 창 보기", action: #selector(openLCD), target: self),
                   previewMenuItem("불투명도", submenu: Self.opacityMenu()), Self.hiddenMenuItem(), .separator(),
                   previewMenuItem("이 프리뷰 숨김", action: #selector(dismissPreview), target: self)]
        return m
    }
    @objc private func openLCD() { onOpen() }
    @objc private func dismissPreview() { close() }
    fileprivate func changed() { DispatchQueue.main.async { [onStateChange] in onStateChange() } }
    private func recordManualPlacement() { manualFrame = panel.frame; changed() }
    func windowDidBecomeKey(_ n: Notification) { changed() }
    func windowDidResignKey(_ n: Notification) { changed() }
    func windowDidChangeOcclusionState(_ n: Notification) { changed() }
    func windowDidMiniaturize(_ n: Notification) { changed() }
    func windowDidDeminiaturize(_ n: Notification) { changed() }
    func windowDidChangeScreen(_ n: Notification) { changed() }
    func windowWillClose(_ n: Notification) { dismissed = true; changed() }
    func windowDidMove(_ n: Notification) {
        if !applyingLayout, let lastLayoutFrame, panel.frame != lastLayoutFrame { recordManualPlacement() }
    }
}
