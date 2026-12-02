import AppKit
import UniformTypeIdentifiers

func framebufferScreens(of device: NSObject) -> [NSObject] {
    let ports = (device.value(forKey: "io") as? NSObject)?.value(forKey: "ioPorts") as? [NSObject] ?? []
    return ports.compactMap { $0.perform(NSSelectorFromString("descriptor"))?.takeUnretainedValue() as? NSObject }
        .filter { $0.responds(to: NSSelectorFromString("framebufferSurface")) && framebuffer(of: $0) != nil }
}
func framebuffer(of screen: NSObject) -> IOSurfaceRef? {
    guard let raw = screen.perform(NSSelectorFromString("framebufferSurface"))?.takeUnretainedValue() else { return nil }
    return (raw as! IOSurfaceRef)
}
func shownScreen(of device: NSObject, active: ActiveScreen?) -> NSObject? {
    let screens = framebufferScreens(of: device)
    let size: (NSObject) -> CGSize = { framebuffer(of: $0).map { CGSize(width: IOSurfaceGetWidth($0), height: IOSurfaceGetHeight($0)) } ?? .zero }
    if let active, let match = screens.first(where: {
        let px = size($0); return abs(px.width / active.unrotated.width - px.height / active.unrotated.height) < 0.02
    }) { return match }
    return screens.max { size($0).width * size($0).height < size($1).width * size($1).height }
}

/// Mac virtual key codes (kVK_*) to USB HID keyboard usages (page 7).
let hidUsages: [UInt16: UInt64] = [
    0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, 0x03: 0x09, 0x05: 0x0A, 0x04: 0x0B, 0x22: 0x0C, 0x26: 0x0D, 0x28: 0x0E, 0x25: 0x0F, 0x2E: 0x10,
    0x2D: 0x11, 0x1F: 0x12, 0x23: 0x13, 0x0C: 0x14, 0x0F: 0x15, 0x01: 0x16, 0x11: 0x17, 0x20: 0x18, 0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B, 0x10: 0x1C, 0x06: 0x1D,
    0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22, 0x16: 0x23, 0x1A: 0x24, 0x1C: 0x25, 0x19: 0x26, 0x1D: 0x27,
    0x24: 0x28, 0x35: 0x29, 0x33: 0x2A, 0x30: 0x2B, 0x31: 0x2C, 0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F, 0x1E: 0x30, 0x2A: 0x31, 0x29: 0x33, 0x27: 0x34, 0x32: 0x35,
    0x2B: 0x36, 0x2F: 0x37, 0x2C: 0x38, 0x39: 0x39, 0x0A: 0x64,
    0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F, 0x62: 0x40, 0x64: 0x41, 0x65: 0x42, 0x6D: 0x43, 0x67: 0x44, 0x6F: 0x45,
    0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C, 0x77: 0x4D, 0x79: 0x4E, 0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52,
    0x47: 0x53, 0x4B: 0x54, 0x43: 0x55, 0x4E: 0x56, 0x45: 0x57, 0x4C: 0x58, 0x53: 0x59, 0x54: 0x5A, 0x55: 0x5B, 0x56: 0x5C, 0x57: 0x5D, 0x58: 0x5E, 0x59: 0x5F,
    0x5B: 0x60, 0x5C: 0x61, 0x52: 0x62, 0x41: 0x63, 0x51: 0x67, 0x66: 0x91, 0x68: 0x90,
    0x3B: 0xE0, 0x38: 0xE1, 0x3A: 0xE2, 0x37: 0xE3, 0x3E: 0xE4, 0x3C: 0xE5, 0x3D: 0xE6, 0x36: 0xE7,
]

final class SimulatorScreenView: NSView {
    private static let rotDeg: [String: CGFloat] = ["rot90": -90, "rot180": 180, "rot270": 90]
    private static let modMap: [UInt16: NSEvent.ModifierFlags] = [0x38: .shift, 0x3C: .shift, 0x3B: .control, 0x3E: .control, 0x3A: .option, 0x3D: .option, 0x37: .command, 0x36: .command]
    let screenLayer = CALayer(), touchOverlay = SimulatorTouchOverlay()
    private let inspectionLayer = CAShapeLayer(), inspectionCaption = CATextLayer()
    private var inspectionSuppressedKeys: Set<UInt16> = []
    var inspectionFrame: CGRect? { didSet { needsLayout = true } }
    var rotation = "rot0" { didSet { needsLayout = true } }
    var pixels = CGSize(width: 1, height: 1) { didSet { needsLayout = true } }
    var deviceMask: SimulatorDeviceMask? { didSet { needsLayout = true } }
    var shownPoints = CGSize(width: 1, height: 1), inspectionPicking = false
    var onInspectionPick: (CGPoint) -> Void = { _ in }, onInspectionPickEnd: () -> Void = {}
    weak var owner: SimulatorWindow?
    var touching = false, twoFingers = false, keyboardEnabled = true, lastFingers: (CGPoint, CGPoint?)?, scrollFinger: CGPoint?

    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true; layer!.backgroundColor = NSColor.black.cgColor
        screenLayer.contentsGravity = .resize; screenLayer.magnificationFilter = .linear
        inspectionLayer.fillColor = NSColor.clear.cgColor; inspectionLayer.strokeColor = NSColor.systemYellow.cgColor
        inspectionLayer.lineWidth = 3; inspectionLayer.lineDashPattern = [6, 3]; inspectionLayer.zPosition = 20
        inspectionCaption.string = "AX 선택 · 읽은 시점"; inspectionCaption.fontSize = 11
        inspectionCaption.foregroundColor = NSColor.black.cgColor; inspectionCaption.backgroundColor = NSColor.systemYellow.cgColor
        inspectionLayer.addSublayer(inspectionCaption)
        [screenLayer, touchOverlay.layer, inspectionLayer].forEach { layer!.addSublayer($0) }
    }
    required init?(coder: NSCoder) { fatalError() }
    var turned: Bool { rotation == "rot90" || rotation == "rot270" }
    var scale: CGFloat { min(bounds.width / shownPoints.width, bounds.height / shownPoints.height) }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }

    override func layout() {
        super.layout()
        let shown = turned ? CGSize(width: pixels.height, height: pixels.width) : pixels
        let fit = min(bounds.width / shown.width, bounds.height / shown.height)
        let center = CGPoint(x: bounds.midX, y: bounds.midY), backing = window?.backingScaleFactor ?? 2
        let xform = CGAffineTransform(rotationAngle: (Self.rotDeg[rotation] ?? 0) * .pi / 180)
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        screenLayer.bounds = CGRect(x: 0, y: 0, width: pixels.width * fit, height: pixels.height * fit)
        screenLayer.position = center; screenLayer.setAffineTransform(xform)
        if let deviceMask {
            let mask = layer!.mask ?? CALayer(); mask.contents = deviceMask.image
            mask.bounds = CGRect(origin: .zero, size: turned ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
            mask.position = center; mask.setAffineTransform(xform); layer!.mask = mask
        } else { layer!.mask = nil }
        inspectionLayer.frame = bounds
        if let rect = inspectionFrame, let tl = simulatorTouchPosition(rect.origin, viewport: bounds, screen: shownPoints),
           let br = simulatorTouchPosition(CGPoint(x: rect.maxX, y: rect.maxY), viewport: bounds, screen: shownPoints) {
            let fitted = CGRect(x: tl.x, y: br.y, width: br.x - tl.x, height: tl.y - br.y).intersection(bounds)
            inspectionLayer.path = fitted.isEmpty || fitted.isNull ? nil : CGPath(rect: fitted, transform: nil)
            inspectionCaption.frame = CGRect(x: fitted.minX, y: min(bounds.maxY - 18, fitted.maxY), width: 150, height: 18)
            inspectionCaption.contentsScale = backing; inspectionLayer.isHidden = fitted.isEmpty
        } else { inspectionLayer.isHidden = true }
        touchOverlay.layout(viewport: bounds, screen: shownPoints, backingScale: backing)
    }

    func screenPoint(_ event: NSEvent, clamp: Bool) -> CGPoint? {
        guard let s = simulatorScreenPoint(convert(event.locationInWindow, from: nil), viewport: bounds, screen: shownPoints, clamp: clamp) else { return nil }
        return !clamp && deviceMask?.contains(s, size: shownPoints, rotation: rotation) == false ? nil : s
    }
    func fingers(_ event: NSEvent, clamp: Bool) -> (CGPoint, CGPoint?)? {
        screenPoint(event, clamp: clamp).map { ($0, twoFingers ? CGPoint(x: shownPoints.width - $0.x, y: shownPoints.height - $0.y) : nil) }
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self); guard owner?.pointerGeometryReady != false else { return }
        if inspectionPicking { if let p = screenPoint(event, clamp: false) { onInspectionPick(p) }; return }
        twoFingers = event.modifierFlags.contains(.option)
        guard let (p, q) = fingers(event, clamp: false) else { return }
        touching = true; lastFingers = (p, q); owner?.touch(p, q, phase: 0)
    }
    private func moveOrEndTouch(_ event: NSEvent, phase: UInt64) {
        guard touching, let (p, q) = fingers(event, clamp: true) else { return }
        touching = phase == 1; lastFingers = touching ? (p, q) : nil; owner?.touch(p, q, phase: phase)
    }
    override func mouseDragged(with event: NSEvent) { moveOrEndTouch(event, phase: 1) }
    override func mouseUp(with event: NSEvent) { moveOrEndTouch(event, phase: 2) }
    func button(for event: NSEvent) -> UInt64? {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == [.command, .shift] ? [0x04: 0x40, 0x25: 0x30][event.keyCode] : nil
    }
    private func isToolboxShortcut(_ e: NSEvent) -> Bool { e.keyCode == 0x11 && e.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift] }
    override func keyDown(with event: NSEvent) {
        if inspectionPicking { inspectionSuppressedKeys.insert(event.keyCode); if event.keyCode == 53 { onInspectionPickEnd() }; return }
        inspectionSuppressedKeys.remove(event.keyCode)
        guard owner?.content.rotationPresentationActive != true, keyboardEnabled, !event.isARepeat else { return }
        if let btn = button(for: event) { owner?.button(btn); return }
        guard let usage = hidUsages[event.keyCode] else { return }
        owner?.key(usage, down: true); if event.modifierFlags.contains(.command) { owner?.key(usage, down: false) }
    }
    override func keyUp(with event: NSEvent) {
        if inspectionSuppressedKeys.remove(event.keyCode) != nil || inspectionPicking || isToolboxShortcut(event) { return }
        if button(for: event) == nil, let usage = hidUsages[event.keyCode] { owner?.key(usage, down: false) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else { return false }
        if isToolboxShortcut(event) { owner?.toggleToolbox(); return true }; keyDown(with: event); return true
    }
    override func flagsChanged(with event: NSEvent) {
        guard !inspectionPicking, keyboardEnabled, owner?.content.rotationPresentationActive != true, let usage = hidUsages[event.keyCode] else { return }
        if event.keyCode == 0x39 { owner?.key(usage, down: true); owner?.key(usage, down: false); return }
        owner?.key(usage, down: event.modifierFlags.contains(Self.modMap[event.keyCode] ?? []))
    }
    override func resignFirstResponder() -> Bool { releaseInput(); return super.resignFirstResponder() }
    func releaseInput() { owner?.releaseManualInput(contacts: takeContacts()) }
    func takeContacts() -> [(CGPoint, CGPoint?)] {
        let out = (touching ? lastFingers.map { [$0] } ?? [] : []) + (scrollFinger.map { [($0, nil)] } ?? [])
        touching = false; twoFingers = false; lastFingers = nil; scrollFinger = nil; return out
    }
    override func scrollWheel(with event: NSEvent) {
        guard !inspectionPicking, event.momentumPhase.isEmpty, let owner, owner.pointerGeometryReady else { return }
        let step = (event.hasPreciseScrollingDeltas ? 1 : 10) / scale, dx = event.scrollingDeltaX * step, dy = event.scrollingDeltaY * step
        if owner.isWatch { owner.crown(event.phase.isEmpty ? nil : UInt64(event.phase.rawValue), dy); return }
        let clamp: (CGPoint) -> CGPoint = { CGPoint(x: min(max($0.x, 0), self.shownPoints.width), y: min(max($0.y, 0), self.shownPoints.height)) }
        switch event.phase {
        case .began: if let p = screenPoint(event, clamp: false) { scrollFinger = p; owner.touch(p, nil, phase: 0) }
        case .changed: if let p = scrollFinger { let n = clamp(CGPoint(x: p.x + dx, y: p.y + dy)); scrollFinger = n; owner.touch(n, nil, phase: 1) }
        case .ended, .cancelled: if let p = scrollFinger { scrollFinger = nil; owner.touch(p, nil, phase: 2) }
        default:
            guard event.phase.isEmpty, let p = screenPoint(event, clamp: false) else { return }
            let len = hypot(dx, dy), stretch = len > 0 ? 1 + 10 / len : 1
            owner.drag(from: p, to: clamp(CGPoint(x: p.x + dx * stretch, y: p.y + dy * stretch)))
        }
    }
}

/// One simulator's window. Main thread only, except refresh(), which reads CoreDevice off it.
final class SimulatorWindow: NSObject, NSWindowDelegate {
    let id: String, device: NSObject, window: NSWindow, view: SimulatorScreenView
    let toolbox: SimulatorToolboxView, content: SimulatorLCDContentView, token = NSUUID()
    private(set) var toolbarDocking: SimulatorToolbarDocking?
    private lazy var inspector = SimulatorInspectorCoordinator(owner: self)
    private lazy var hostActions = SimulatorHostActions(deviceID: id)
    private var applyingFrame = false, manipulating = false, capturePending = false, toolsBeforeFocus = false
    private var recordingActive = false, recordingClock: Timer?, recordingStart: Date?
    private var deviceMasks: [String: SimulatorDeviceMask] = [:], committedPointerGeometryReady = true
    private var presentingRotation = false, geometryRevision: UInt64 = 0, rotationReadbackFeedback: [String: Any]?
    var screen: NSObject?, surface: IOSurfaceRef?, active: ActiveScreen?, preview: SimulatorPreviewWindow?, previewView: SimulatorScreenView?
    var touchesActive = false, drawPending = false, timer: Timer?, isWatch = false, heldKeys: Set<UInt64> = []
    var inspectionHostWorkSettled: Bool { inspector.hostWorkSettled }
    var deviceName: String { device.value(forKey: "name") as? String ?? id }
    private var runtimeName: String { (device.value(forKey: "runtime") as? NSObject)?.value(forKey: "name") as? String ?? "OS" }
    private var displayScalePercent: Double { Double(view.bounds.width / max(1, view.shownPoints.width) * 100) }
    var pointerGeometryReady: Bool {
        get { committedPointerGeometryReady && !content.rotationPresentationActive }
        set { committedPointerGeometryReady = newValue }
    }

    init(device: NSObject, active: ActiveScreen?) {
        self.device = device; id = udid(of: device)
        let points = active?.points ?? screenSize(of: device), visible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 800)
        let fit = min(max(1, 420 / points.height), visible.height * 0.85 / points.height, visible.width * 0.85 / points.width)
        view = SimulatorScreenView(frame: NSRect(x: 0, y: 0, width: points.width * fit, height: points.height * fit))
        let watch = ((device.value(forKey: "runtime") as? NSObject)?.value(forKey: "name") as? String ?? "").hasPrefix("watchOS")
        toolbox = SimulatorToolboxView(deviceName: device.value(forKey: "name") as? String ?? "Simulator", isWatch: watch)
        content = SimulatorLCDContentView(lcd: view, tools: toolbox, appearance: simulatorDeviceAppearance(device))
        window = SimulatorDeviceWindow(contentRect: view.frame, styleMask: [.borderless, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false; window.isOpaque = false; window.backgroundColor = .clear; window.isMovable = true
        window.isMovableByWindowBackground = false; window.alphaValue = 1; window.hasShadow = false; window.collectionBehavior.insert(.moveToActiveSpace)
        content.externalToolbar = false; window.contentView = content; view.owner = self; window.makeFirstResponder(view); isWatch = watch
        wireCallbacks(); toolbox.useInspectionPresentation(); window.delegate = self; window.center()
        show(active); resizeLCD(CGSize(width: points.width * fit, height: points.height * fit))
        let docking = SimulatorToolbarDocking(ownerID: id, name: deviceName, device: window, chrome: content.chrome, tools: toolbox, compactControls: true)
        toolbarDocking = docking
        docking.onInputCleanup = { [weak self] in self?.view.releaseInput(); self?.window.endEditing(for: nil); self?.content.chrome.closePopovers() }
        docking.onDeviceMenu = content.chrome.onMenu; docking.onStateChange = { menuBar?.refreshWindowStatus() }
        docking.onSettings = { DecisionSettingsWindow.shared.show() }; docking.restoreDeviceFrame()
        if UserDefaults.standard.bool(forKey: "simulatorToolbox.\(id)") { setToolbox(true) }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }

    private func wireCallbacks() {
        let chrome = content.chrome
        toolbox.onRun = { [weak self] args in
            guard let device = self?.device else { return }
            handleQueue.async {
                let prev = currentSession; currentSession = nil; defer { currentSession = prev }
                _ = try? executeSimulatorCommand(args, device: device, activity: SimulatorToolActivity(arguments: args, source: "직접 조작"))
            }
        }
        toolbox.onCloseInspection = { [weak self] in self?.toggleToolbox() }
        toolbox.onOpen3D = { [weak self] in self?.view.releaseInput(); self?.inspector.open() }
        toolbox.onInspectionSelection = { [weak self] in self?.view.inspectionFrame = $0 }
        toolbox.onInspectionPickMode = { [weak self] on in
            self?.view.releaseInput(); self?.view.inspectionPicking = on
            if on { self?.window.makeKey(); self?.window.makeFirstResponder(self?.view) }
        }
        toolbox.onAvailabilityChanged = { [weak self] in self?.content.chrome.setBusy($0) }
        toolbox.onPresentReport = { [weak self] in self?.content.chrome.presentReport($0, from: $1, first: $2) }
        toolbox.onShowPersistentResult = { [weak self] in self?.showInspection(results: true) }
        view.onInspectionPick = { [weak self] in self?.toolbox.pickInspection(at: $0) }
        view.onInspectionPickEnd = { [weak self] in self?.toolbox.endInspectionPick(); self?.toolbox.focusInspection() }
        chrome.onRun = { [weak self] args in self?.view.releaseInput(); self?.capturePending = args.str("action") == "screenshot"; self?.toolbox.submitFromChrome(args) }
        chrome.onMenu = { [weak self] in self?.deviceMenu() ?? NSMenu() }
        chrome.onCleanup = { [weak self] in self?.view.releaseInput() }
        chrome.onReadEnvironment = { [weak self] in self?.hostActions.readEnvironment() }
        chrome.currentDisplayScale = { [weak self] in self?.content.layoutSubtreeIfNeeded(); return self?.displayScalePercent ?? 100 }
        chrome.onViewAction = { [weak self] action, value in
            switch action {
            case "focus": self?.toggleFocus()
            case "tools": self?.content.chrome.closePopovers(); self?.toggleToolbox()
            case "keyboard": self?.toggleKeyboard()
            case "touches": self?.toggleTouches()
            case "size": self?.resizeToPercentage(value)
            default: break
            }
        }
        chrome.onManage = { SimulatorPreparationWindow.shared.show() }; chrome.onTools = { [weak self] in self?.showInspection() }
        chrome.onKeyboard = { [weak self] in self?.toggleKeyboard() }; chrome.onTouches = { [weak self] in self?.toggleTouches() }
        chrome.onResponse = { [weak self] in self?.toolbox.showResponse(from: $0) }
        chrome.onHost = { [weak self] in self?.hostActions.run(option: $0, value: $1) }; chrome.onRecord = { [weak self] in self?.toggleRecording() }
        let startM: () -> Void = { [weak self] in self?.setManipulating(true) }, endM: () -> Void = { [weak self] in self?.setManipulating(false) }
        chrome.grip.onManipulate = startM; chrome.grip.onEndManipulate = endM; chrome.resize.onManipulate = startM; chrome.resize.onEndManipulate = endM
        hostActions.onBusy = { [weak self] in self?.content.chrome.setHostBusy($0) }
        hostActions.onSetting = { [weak self] in self?.content.chrome.receiveSetting($0, update: $1) }
        hostActions.onState = { [weak self] in self?.content.chrome.showFeedback($0, failed: $1) }
        hostActions.onRecording = { [weak self] in self?.updateRecording(active: $0, caption: $1) }
        content.rotationPresentationDidEnd = { [weak self] in self?.toolbarDocking?.deviceDidMove(); self?.updatePreview() }
    }
    private func setManipulating(_ active: Bool) {
        manipulating = active; if active { content.chrome.closePopovers(); view.releaseInput() } else { constrainToScreen(); toolbarDocking?.deviceDidMove() }
    }
    private func toggleRecording() {
        if recordingActive { hostActions.stopRecording(); return }
        let activeID = active?.id
        handleQueue.async { [weak self] in
            guard let self else { return }
            let displayID = simulatorRecordingDisplayID(activeID: activeID, displays: displays(of: self.id))
            DispatchQueue.main.async { [weak self] in
                if let self, self.window.isVisible, self.active?.id == activeID { self.hostActions.startRecording(display: displayID) }
            }
        }
    }
    private func updateRecording(active: Bool, caption: String) {
        recordingActive = active; recordingClock?.invalidate(); recordingClock = nil; recordingStart = active ? Date() : nil
        content.chrome.updateRecording(active, caption: active ? "정지 0:00" : "녹화")
        guard active else { content.chrome.showFeedback(caption); return }
        recordingClock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let start = self.recordingStart else { return }
            let s = Int(Date().timeIntervalSince(start)); self.content.chrome.updateRecording(true, caption: String(format: "정지 %d:%02d", s / 60, s % 60))
        }
    }

    func clearTouchOverlays() { view.touchOverlay.clear(); previewView?.touchOverlay.clear() }
    func presentRotation(_ active: ActiveScreen, signedQuarterTurns: Int) {
        guard signedQuarterTurns != 0 else { show(active); return }
        view.releaseInput(); content.prepareRotationPresentation(); presentingRotation = true; show(active); presentingRotation = false
        content.layoutSubtreeIfNeeded(); content.animateRotationPresentation(signedQuarterTurns: signedQuarterTurns)
    }
    func show(_ active: ActiveScreen?) {
        let sameScreen = self.active?.id == active?.id && self.active?.rotation == active?.rotation
        let sameGeom = sameScreen && self.active?.target == active?.target && self.active?.points == active?.points
        let changed = !sameGeom || self.active?.guestRotation != active?.guestRotation
        if !presentingRotation, content.rotationPresentationActive, !sameScreen { content.cancelRotationPresentation() }
        if !sameGeom { geometryRevision &+= 1 }
        let prev = view.shownPoints; if !sameScreen { view.releaseInput(); clearTouchOverlays() }
        self.active = active
        if changed { invalidateInspectionContext(reason: "화면이나 방향이 바뀌었습니다. 새로 캡처하세요.") }
        let next = shownScreen(of: device, active: active)
        if next !== screen { if !changed { invalidateInspectionContext(reason: "화면 연결이 바뀌었습니다. 새로 캡처하세요.") }; stopCallbacks(); screen = next; startCallbacks() }
        let hadSurface = surface != nil; surface = screen.flatMap(framebuffer(of:))
        if hadSurface != (surface != nil), !changed { invalidateInspectionContext(reason: "화면 연결 상태가 바뀌었습니다. 새로 캡처하세요.") }
        view.screenLayer.contents = surface; if let surface { view.pixels = CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface)) }
        view.rotation = active?.rotation ?? "rot0"; content.body.orientationQuarterTurns = rotationQuarterTurns(view.rotation)
        let points = active?.points ?? screenSize(of: device), maskKey = active?.id ?? "main"
        view.shownPoints = points; content.screen = points
        let mask = deviceMasks[maskKey] ?? content.deviceAppearance.mask(for: points, rotation: view.rotation)
        deviceMasks[maskKey] = mask; view.deviceMask = mask
        content.screenCornerFraction = mask.map { $0.cornerFraction * CGFloat($0.bitmap.pixelsWide) / CGFloat(min($0.bitmap.pixelsWide, $0.bitmap.pixelsHigh)) }
            ?? (content.deviceAppearance.fallbackCorner / min(points.width, points.height))
        view.needsLayout = true
        if !manipulating && prev != points && prev.width > 1 && prev.height > 1 {
            let s = min(view.bounds.width / prev.width, view.bounds.height / prev.height); resizeLCD(CGSize(width: points.width * s, height: points.height * s))
        }
        toolbox.updateScreen(points, name: "\(deviceName) · \(active?.name ?? "LCD")", foldable: active?.foldable ?? false,
                             rotation: view.rotation, screenID: maskKey, guestRotation: active?.guestRotation ?? "rot0")
        content.chrome.updateDevice(name: deviceName, runtime: runtimeName, connected: surface != nil && isBooted(device),
                                    foldable: active?.foldable ?? false, isWatch: isWatch, rotation: view.rotation, primaryDisplay: active?.primary ?? true)
        content.needsLayout = true; window.title = active.map { "\(deviceName) — \($0.name)" } ?? deviceName
        updatePreview(); menuBar?.refreshWindowStatus()
    }

    func showPreview() {
        guard needsPreview, !SimulatorPreviewWindow.isHiddenByUser else { return }
        preparePreview(); preview?.resume(); SimulatorPreviewStacks.shared.update()
        if preview?.isCollapsed == true { SimulatorPreviewStacks.shared.revealOverflow(id) }
        else if preview?.panel.isVisible == true { preview?.show() }
        menuBar?.refreshWindowStatus()
    }
    var previewEligible: Bool { !SimulatorPreviewWindow.isHiddenByUser && !NSApp.isHidden && (window.isVisible || window.isMiniaturized) && preview?.dismissed != true && needsPreview }
    var needsPreview: Bool {
        let s = view.shownPoints, w = s.width * view.scale, h = s.height * view.scale
        let rect = CGRect(x: view.bounds.midX - w / 2, y: view.bounds.midY - h / 2, width: w, height: h)
        var shapes = Dictionary(uniqueKeysWithValues: simulatorWindows.values.filter { $0 !== self }.map { o in
            (o.window.windowNumber, o.content.opaqueFrames.map { o.window.convertToScreen(o.content.convert($0, to: nil)) })
        })
        for o in simulatorWindows.values { for (n, f) in o.toolbarDocking?.opaqueWindowShapes ?? [:] { shapes[n] = f } }
        let ignored = Set(simulatorWindows.values.compactMap { $0.preview?.panel.windowNumber })
            .union(SimulatorPreviewStacks.shared.windowNumbers).union(toolbarDocking?.panelWindowNumbers ?? [])
        return simulatorWindowNeedsPreview(window, ignoring: ignored, contentFrame: window.convertToScreen(view.convert(rect, to: nil)), shapedWindows: shapes)
    }

    private func showInspection(results: Bool = false) {
        content.chrome.closePopovers(); view.releaseInput(); if content.focused { toggleFocus() }
        setToolbox(true) { [weak self] in self?.toolbox.selectResults(results); self?.toolbox.focusInspection() }
    }
    @objc func toggleToolbox() {
        content.cancelRotationPresentation(); view.releaseInput(); window.makeFirstResponder(view)
        if content.focused { toggleFocus(); if content.toolsVisible { return } }
        setToolbox(!content.toolsVisible)
    }
    private func setToolbox(_ expanded: Bool, completion: @escaping () -> Void = {}) {
        if !expanded { SimulatorAXHostLifecycle.shared.cancelPendingReads(deviceID: id); toolbox.cancelPendingAXRead(); toolbox.invalidateInspection() }
        let lcd = view.bounds.size
        content.chrome.toolsVisible = expanded; content.chrome.updateControls(); UserDefaults.standard.set(expanded, forKey: "simulatorToolbox.\(id)")
        if let toolbarDocking { content.toolsVisible = expanded; toolbarDocking.setAdvancedVisible(expanded); menuBar?.refreshWindowStatus(); completion(); return }
        if expanded { content.toolsVisible = true; resizeLCD(lcd) }
        content.animateTools(expanded) { [weak self] in
            guard let self else { return }
            if !expanded { self.resizeLCD(self.view.bounds.size) }
            self.content.needsLayout = true; self.content.layoutSubtreeIfNeeded(); menuBar?.refreshWindowStatus(); completion()
        }
    }
    private func applyWindowFrame(_ frame: CGRect) { applyingFrame = true; window.setFrame(frame, display: true); applyingFrame = false; content.needsLayout = true }
    private func resizeLCD(_ size: CGSize) {
        let vis = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
        let chromeH = window.frame.height - window.contentRect(forFrameRect: window.frame).height
        let pts = content.screen, minS = 160 / max(1, max(pts.width, pts.height))
        let contentSz: (CGSize) -> CGSize = { simulatorLCDContentSize(forLCD: $0, bezel: self.content.deviceAppearance.bezel, toolsVisible: false, focused: self.content.focused, externalToolbar: self.content.externalToolbar) }
        let minSz = contentSz(CGSize(width: pts.width * minS, height: pts.height * minS))
        window.contentMinSize = CGSize(width: min(vis.width, minSz.width), height: min(vis.height - chromeH, minSz.height))
        guard !window.styleMask.contains(.fullScreen) else { content.needsLayout = true; return }
        let req = contentSz(size), desired = CGSize(width: min(vis.width, max(minSz.width, req.width)), height: min(vis.height - chromeH, max(minSz.height, req.height)))
        var frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: desired))
        frame.origin = CGPoint(x: min(max(window.frame.minX, vis.minX), vis.maxX - frame.width), y: min(max(window.frame.maxY - frame.height, vis.minY), vis.maxY - frame.height))
        content.lcdSizeLimit = size; applyWindowFrame(frame); content.layoutSubtreeIfNeeded()
        content.chrome.displayScale = displayScalePercent; content.chrome.updateControls()
    }

    func takeInputForPoseChange() -> (keys: Set<UInt64>, contacts: [(CGPoint, CGPoint?)], screen: ActiveScreen?) {
        invalidateInspectionContext(reason: "기기 방향을 변경하고 있습니다."); pointerGeometryReady = false; geometryRevision &+= 1
        let keys = heldKeys; heldKeys.removeAll(); return (keys, view.takeContacts(), active)
    }
    func commandStarted(_ activity: SimulatorToolActivity) {
        if activity.mutatesDevice { invalidateInspectionContext(reason: "기기 입력으로 캡처가 오래되었습니다. 새로 캡처하세요.") }
        else if activity.action == "axAction" { inspector.invalidate(reason: "접근성 동작으로 뷰가 바뀔 수 있습니다. 새로 캡처하세요.") }
        if activity.action == "hinge" { content.cancelRotationPresentation() }
        rotationReadbackFeedback = nil; toolbox.start(activity)
        if ["type", "key", "paste"].contains(activity.action) { content.chrome.inputStarted(activity.title) }
        content.chrome.showFeedback("실행 중 · " + activity.title)
    }
    private func patchRotationFeedback(_ base: [String: Any], mutate: (inout [String: Any]) -> Bool) -> [String: Any]? {
        var fb = base, st = fb.dict("structuredContent") ?? [:], rot = st.dict("rotation") ?? [:]
        guard mutate(&rot) else { return nil }
        st["rotation"] = rot; fb["structuredContent"] = st; content.chrome.finishRotationFeedback(fb); return fb
    }
    func observedRotation(_ obs: SimulatorRotationObservation?) {
        guard let fb = rotationReadbackFeedback, let obs else { return }
        _ = patchRotationFeedback(fb) { r in
            guard let target = r.str("requestedOrientation").flatMap(SimulatorOrientation.init(rawValue:)) else { return false }
            r["confirmationPending"] = false; r["screenConfirmed"] = obs.inferredOrientation == target
            r["screenChanged"] = r.str("screenOrientation") != obs.rotation; r["screenOrientation"] = obs.rotation; return true
        }
    }
    func commandFinished(_ activity: SimulatorToolActivity, response: [String: Any]) {
        guard toolbox.finish(activity, response: response) else { return }
        let failed = response.bool("isError") == true
        if activity.action == "rotate" { if failed { content.cancelRotationPresentation() } else { pointerGeometryReady = true } }
        content.chrome.commandFinished(action: activity.action, failed: failed)
        let items = response.dicts("content") ?? [], message = items.compactMap { $0.str("text") }.joined(separator: " ")
        if ["type", "key", "paste"].contains(activity.action) { content.chrome.inputFinished(message.isEmpty ? activity.title + " 응답 완료" : message, failed: failed) }
        if activity.action == "rotate" && !failed {
            rotationReadbackFeedback = patchRotationFeedback(response) { r in
                if let exp = r.str("presentationOrientation") {
                    content.layoutSubtreeIfNeeded()
                    r["presentationConfirmed"] = surface != nil && active?.rotation == exp && view.rotation == exp
                        && view.shownPoints == active?.points && view.bounds.width > 1 && view.bounds.height > 1
                }
                return true
            }
        } else { content.chrome.showFeedback(failed ? "실패 · " + message : "응답 완료 · " + activity.title, failed: failed) }
        guard capturePending, activity.source == "직접 조작", activity.action == "screenshot" else { return }
        capturePending = false; guard !failed else { return }
        guard let data = simulatorActiveCaptureData(items) else { content.chrome.showFeedback("캡처 실패 · 이미지 없음", failed: true); return }
        let save = NSSavePanel(); save.allowedContentTypes = [.jpeg]
        save.nameFieldStringValue = "Simulator-\(id.prefix(8))-\(Int(Date().timeIntervalSince1970)).jpg"
        save.beginSheetModal(for: window) { [weak self] res in
            guard let self else { return }
            guard res == .OK, let url = save.url else { self.content.chrome.showFeedback("캡처 저장 취소"); return }
            do { try data.write(to: url, options: .atomic); self.content.chrome.showFeedback("저장됨 · " + url.lastPathComponent) }
            catch { self.content.chrome.showFeedback("저장 실패 · " + error.localizedDescription, failed: true) }
        }
    }

    @objc func toggleFocus() {
        content.cancelRotationPresentation(); view.releaseInput(); window.makeFirstResponder(view); content.chrome.closePopovers()
        let size = view.bounds.size
        if !content.focused { toolsBeforeFocus = content.toolsVisible; content.animateTools(false, animated: false) {} }
        content.focused.toggle()
        if !content.focused, toolsBeforeFocus { content.animateTools(true, animated: false) {} }
        content.chrome.toolsVisible = content.toolsVisible; content.chrome.focused = content.focused; content.chrome.updateControls()
        toolbarDocking?.setAdvancedVisible(content.toolsVisible); toolbarDocking?.setFocused(content.focused); resizeLCD(size)
    }
    private func toggleKeyboard() {
        view.releaseInput(); view.keyboardEnabled.toggle(); content.chrome.keyboardEnabled = view.keyboardEnabled; content.chrome.updateControls()
        if !content.chrome.hasOpenPopover { window.makeFirstResponder(view) }
    }
    private func toggleTouches() {
        let vis = !content.chrome.touchesVisible; content.chrome.touchesVisible = vis
        view.touchOverlay.layer.isHidden = !vis; previewView?.touchOverlay.layer.isHidden = !vis; content.chrome.updateControls()
    }
    private func resizeToPercentage(_ pct: Int) {
        view.releaseInput()
        if pct == 0 { window.center(); constrainToScreen(); return }
        let s = CGFloat(pct) / 100; resizeLCD(CGSize(width: view.shownPoints.width * s, height: view.shownPoints.height * s))
    }
    func deviceMenu() -> NSMenu {
        let menu = NSMenu(title: "기기")
        simulatorAddMenuItem(menu, "집중 모드", state: content.focused) { [weak self] in self?.toggleFocus() }
        simulatorAddMenuItem(menu, "검사 도구 · ⇧⌘T", state: content.toolsVisible) { [weak self] in self?.toggleToolbox() }
        simulatorAddMenuItem(menu, "도구로 키보드 포커스 이동") { [weak self] in self?.view.releaseInput(); self?.content.chrome.focusTools() }
        simulatorAddMenuItem(menu, "활동 및 캡처 응답") { [weak self] in
            guard let self else { return }
            if self.content.focused { self.toggleFocus() }
            if let d = self.toolbarDocking { d.showStatusResponse(); return }
            if !self.content.toolsVisible { self.setToolbox(true) { [weak self] in self?.toolbox.showResponse() } } else { self.toolbox.showResponse() }
        }
        simulatorAddMenuItem(menu, "판단 API 설정…") { DecisionSettingsWindow.shared.show() }
        simulatorAddMenuItem(menu, "키보드 입력", state: view.keyboardEnabled) { [weak self] in self?.toggleKeyboard() }
        simulatorAddMenuItem(menu, "터치 표시", state: content.chrome.touchesVisible) { [weak self] in self?.toggleTouches() }
        if let d = toolbarDocking { let l = makeMenuItem("도구 배치 · 분리와 재결합"); l.submenu = d.menu(includeDeviceMenu: false); menu.addItem(l) }
        menu.addItem(.separator())
        for p in [50, 75, 100] { simulatorAddMenuItem(menu, "크기 \(p)%") { [weak self] in self?.resizeToPercentage(p) } }
        simulatorAddMenuItem(menu, "화면 중앙으로 이동") { [weak self] in self?.resizeToPercentage(0) }
        menu.addItem(.separator())
        simulatorAddMenuItem(menu, "최소화") { [weak self] in self?.content.chrome.closePopovers(); self?.view.releaseInput(); self?.window.miniaturize(nil) }
        simulatorAddMenuItem(menu, "창 닫기") { [weak self] in self?.window.close() }
        return menu
    }

    func preparePreview() {
        if preview == nil {
            let pts = view.shownPoints, fit = min(260 / pts.width, 280 / pts.height)
            let img = SimulatorScreenView(frame: NSRect(x: 0, y: 0, width: pts.width * fit, height: pts.height * fit))
            img.layer?.backgroundColor = NSColor.clear.cgColor; img.layer?.cornerRadius = 12; img.layer?.masksToBounds = true
            img.touchOverlay.layer.isHidden = !content.chrome.touchesVisible; previewView = img
            preview = SimulatorPreviewWindow(title: window.title, screenView: img,
                                             onOpen: { [weak self] in if let self { bringSimulatorWindowToFront(self) } },
                                             onStateChange: { menuBar?.refreshWindowStatus() })
        }
        updatePreview()
    }
    func updatePreview() {
        guard let preview, let img = previewView else { return }
        img.screenLayer.contents = surface; img.pixels = view.pixels; img.rotation = view.rotation; img.shownPoints = view.shownPoints; img.deviceMask = view.deviceMask
        preview.panel.title = "프리뷰 — " + window.title; preview.setName(deviceName)
    }

    typealias Register = @convention(c) (AnyObject, Selector, NSUUID, AnyObject) -> Void
    func startCallbacks() {
        guard let screen else { return }
        func reg(_ name: String, _ block: AnyObject) {
            let sel = NSSelectorFromString(name); guard screen.responds(to: sel) else { return }
            unsafeBitCast(screen.method(for: sel), to: Register.self)(screen, sel, token, block)
        }
        let damage: @convention(block) (AnyObject?) -> Void = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.drawPending else { return }; self.drawPending = true
                DispatchQueue.main.async {
                    self.drawPending = false; let sel = NSSelectorFromString("setContentsChanged")
                    self.view.screenLayer.perform(sel); self.previewView?.screenLayer.perform(sel)
                }
            }
        }
        let surfaces: @convention(block) (AnyObject?) -> Void = { [weak self] _ in DispatchQueue.main.async { self?.show(self?.active) } }
        reg("registerCallbackWithUUID:damageRectanglesCallback:", damage as AnyObject)
        reg("registerCallbackWithUUID:ioSurfacesChangeCallback:", surfaces as AnyObject)
    }
    func stopCallbacks() {
        guard let screen else { return }
        for n in ["unregisterDamageRectanglesCallbackWithUUID:", "unregisterIOSurfacesChangeCallbackWithUUID:"] where screen.responds(to: NSSelectorFromString(n)) {
            screen.perform(NSSelectorFromString(n), with: token)
        }
    }
    func refresh() {
        let device = self.device
        handleQueue.async { [weak self] in if let self, DispatchQueue.main.sync(execute: { simulatorWindows[self.id] === self }) { observeSimulator(device) } }
    }

    func perform(invalidating reason: String? = nil, completion: (() -> Void)? = nil, requiresCurrentGeometry: Bool = false, _ work: @escaping (HIDLink, ActiveScreen?) -> Void) {
        if let reason { invalidateInspectionContext(reason: reason) }
        let device = self.device, active = self.active, rev = geometryRevision
        guard !requiresCurrentGeometry || pointerGeometryReady else { completion?(); return }
        handleQueue.async { [weak self] in
            defer { completion?() }
            if requiresCurrentGeometry {
                guard let self, DispatchQueue.main.sync(execute: { self.pointerGeometryReady && self.geometryRevision == rev && simulatorWindows[self.id] === self }) else { return }
                if let active, active.foldable, let pose = simulatorRotationStates[udid(of: device)]?.presentation,
                   active.rotation != pose.screenRotation(inner: !active.primary) { return }
            }
            if let link = try? hidLink(for: device) { work(link, active) }
        }
    }
    func touch(_ point: CGPoint, _ second: CGPoint?, phase: UInt64) {
        perform(invalidating: phase == 0 ? "기기에 터치를 보냈습니다. 새로 캡처하세요." : nil,
                completion: phase == 2 ? DecisionPendingRequests.beginInputCleanup() : nil,
                requiresCurrentGeometry: phase != 2) { $0.touch(point, phase: phase, screen: $1, second: second) }
    }
    func drag(from: CGPoint, to: CGPoint) {
        perform(invalidating: "기기에 드래그를 보냈습니다. 새로 캡처하세요.", requiresCurrentGeometry: true) { link, screen in
            link.touch(from, phase: 0, screen: screen)
            for step in 1...8 { usleep(16_000); let t = CGFloat(step) / 8; link.touch(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), phase: 1, screen: screen) }
            link.touch(to, phase: 2, screen: screen)
        }
    }
    func key(_ usage: UInt64, down: Bool) {
        let finish = down ? nil : (heldKeys.remove(usage) != nil ? DecisionPendingRequests.beginInputCleanup() : nil)
        if down { heldKeys.insert(usage) }
        perform(invalidating: down ? "기기에 키 입력을 보냈습니다. 새로 캡처하세요." : nil, completion: finish) { link, _ in link.key(usage, down: down) }
    }
    func releaseKeys() { releaseManualInput(contacts: []) }
    func releaseManualInput(contacts: [(CGPoint, CGPoint?)]) {
        let keys = heldKeys; guard !keys.isEmpty || !contacts.isEmpty else { return }; heldKeys.removeAll()
        let finish = DecisionPendingRequests.beginInputCleanup(), device = self.device, active = self.active
        handleQueue.async {
            defer { finish() }; guard let link = try? hidLink(for: device) else { return }
            keys.forEach { link.key($0, down: false) }; contacts.forEach { link.touch($0.0, phase: 2, screen: active, second: $0.1) }
        }
    }
    func button(_ usage: UInt64) {
        perform(invalidating: "기기 버튼을 실행했습니다. 새로 캡처하세요.") { link, _ in
            link.button(page: 0x0C, usage: usage, down: true); usleep(100_000); link.button(page: 0x0C, usage: usage, down: false)
        }
    }
    func crown(_ phase: UInt64?, _ dy: Double) {
        perform(invalidating: "Crown 입력으로 화면이 바뀔 수 있습니다. 새로 캡처하세요.") { link, _ in
            if let phase { link.crownEvent(phase, dy) } else { link.crown(dy) }
        }
    }

    private func cancelActiveInteraction() {
        pointerGeometryReady = false; geometryRevision &+= 1; invalidateSimulatorObservation(id)
        view.releaseInput(); content.chrome.grip.cancelDrag(); content.chrome.resize.cancelDrag()
    }
    private func constrainToScreen() {
        guard !applyingFrame, !manipulating, !content.rotationPresentationActive, let vis = window.screen?.visibleFrame else { return }
        let f = simulatorConstrainedFrame(window.frame, to: vis); if f != window.frame { applyWindowFrame(f) }
    }
    func windowDidBecomeKey(_ n: Notification) { recentSimulatorWindowID = id; menuBar?.refreshWindowStatus() }
    func windowDidResignKey(_ n: Notification) { cancelActiveInteraction(); menuBar?.refreshWindowStatus() }
    func windowDidMiniaturize(_ n: Notification) { content.chrome.closePopovers(); view.releaseInput(); toolbarDocking?.suspend(); menuBar?.refreshWindowStatus() }
    func windowDidDeminiaturize(_ n: Notification) { toolbarDocking?.resume(); menuBar?.refreshWindowStatus() }
    func windowDidChangeOcclusionState(_ n: Notification) { menuBar?.refreshWindowStatus() }
    func windowDidChangeScreen(_ n: Notification) { constrainToScreen(); menuBar?.refreshWindowStatus() }
    func windowDidChangeScreenProfile(_ n: Notification) { constrainToScreen() }
    func windowWillStartLiveResize(_ n: Notification) { content.chrome.closePopovers(); content.cancelRotationPresentation() }
    func windowDidMove(_ n: Notification) {
        if !applyingFrame && !content.rotationPresentationActive { if !window.inLiveResize && !manipulating { constrainToScreen() }; toolbarDocking?.deviceDidMove() }
        menuBar?.refreshWindowStatus()
    }
    func windowDidResize(_ n: Notification) {
        if !applyingFrame && !content.rotationPresentationActive { content.lcdSizeLimit = nil; view.releaseInput() }
        content.needsLayout = true; if !content.rotationPresentationActive { toolbarDocking?.deviceDidMove() }; menuBar?.refreshWindowStatus()
    }
    func windowWillClose(_ n: Notification) {
        SimulatorAXHostLifecycle.shared.cancelPendingReads(deviceID: id); invalidateInspectionContext(reason: "LCD 창이 닫혔습니다.")
        inspector.close(); content.cancelRotationPresentation(); cancelActiveInteraction(); content.chrome.closePopovers()
        recordingClock?.invalidate(); recordingClock = nil; hostActions.close(); toolbarDocking?.close()
        toolbox.setFloatingPresentation(false); toolbox.report.close(); clearTouchOverlays(); timer?.invalidate(); stopCallbacks()
        simulatorWindows[id] = nil; preview?.close(); updateSimulatorWindowPresentation()
    }
    private func invalidateInspectionContext(reason: String) {
        SimulatorInspectionHost.invalidate(deviceID: id); toolbox.cancelPendingAXRead(); toolbox.invalidateInspection(); inspector.invalidate(reason: reason)
    }
}

var simulatorWindows: [String: SimulatorWindow] = [:], recentSimulatorWindowID: String?

func updateSimulatorWindowPresentation() {
    let policy: NSApplication.ActivationPolicy = simulatorWindows.isEmpty ? .accessory : .regular
    if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }; menuBar?.refreshWindowStatus()
}
func bringSimulatorWindowToFront(_ open: SimulatorWindow) {
    updateSimulatorWindowPresentation(); recentSimulatorWindowID = open.id
    if open.window.isMiniaturized { open.window.deminiaturize(nil) }
    NSApp.activate(ignoringOtherApps: true); open.window.makeKeyAndOrderFront(nil)
    open.content.layoutSubtreeIfNeeded(); open.window.displayIfNeeded(); open.toolbarDocking?.resume(); menuBar?.refreshWindowStatus()
}
func showSimulatorTouches(_ id: String, contacts: [GestureContact], screen: ActiveScreen?) {
    DispatchQueue.main.async {
        guard let open = simulatorWindows[id] else { return }
        let touching = contacts.contains(where: \.touching), began = touching && !open.touchesActive; open.touchesActive = touching
        if open.active?.id != screen?.id || open.active?.rotation != screen?.rotation {
            if began { open.show(screen) } else { open.clearTouchOverlays(); return }
        }
        open.view.touchOverlay.update(contacts); open.previewView?.touchOverlay.update(contacts)
    }
}
func simulatorWindowAction(_ device: NSObject, active: ActiveScreen?, close: Bool) throws -> String {
    let id = udid(of: device), name = device.value(forKey: "name") as? String ?? id
    if close {
        let closed: Bool = DispatchQueue.main.sync { guard let o = simulatorWindows[id] else { return false }; o.window.close(); return true }
        return closed ? "Closed the window of \(name)." : "\(name) has no mac-cu window open."
    }
    guard shownScreen(of: device, active: active) != nil else {
        throw ToolError("\(name) gave no framebuffer, so mac-cu cannot show its screen. Wait until it has booted, then try again.")
    }
    let pres: (size: CGSize, masked: Bool, tools: Bool) = DispatchQueue.main.sync {
        let o = simulatorWindows[id] ?? SimulatorWindow(device: device, active: active)
        simulatorWindows[id] = o; o.show(active); bringSimulatorWindowToFront(o)
        return (o.view.bounds.size, o.view.deviceMask != nil, o.content.toolsVisible)
    }
    let pts = active?.points ?? screenSize(of: device)
    let material: String = { if #available(macOS 26, *) { return "native Liquid Glass" }; return "system material" }()
    return """
        Opened a window with the live screen of \(name)\(active.map { " (\($0.name))" } ?? ""), \
        \(Int(pts.width))×\(Int(pts.height)) points, shown \(Int(pres.size.width))×\(Int(pres.size.height)) on the Mac. \
        The borderless device has an opaque LCD, a drag handle with a device menu, and Home/Rotate/Fold/Capture controls. Surrounding controls use \(material) and the LCD uses \(pres.masked ? "the simulator model's display mask" : "rounded display corners as a fallback"). \
        The right toolbar has Home, clockwise Rotate, Fold (foldable only), Capture, Record, Lock and More; the bottom toolbar has Input, touch markers, Environment, Location, Inspection and View. \
        Inspection opens the existing tools in a separate owned panel; its layout can follow this device or move independently. \
        Advanced tools are \(pres.tools ? "shown" : "hidden"); Inspection or Shift-Command-T toggles them. Layout is saved per device. \
        Colored numbered fingers follow sent touches and fade on lift. It follows folds and turns, and closes when the simulator \
        shuts down. The user can use the simulator in it: clicks and drags touch (Option-drag: two fingers), the keyboard \
        types into it, scrolling scrolls (the crown on Apple Watch), Shift-Command-H presses home and Shift-Command-L lock. \
        The device menu provides focus mode, size, minimize and close. Drag the visible lower-right grip to resize. Preview opacity never changes the LCD. Close from the device menu or window with close: true.
        """
}
