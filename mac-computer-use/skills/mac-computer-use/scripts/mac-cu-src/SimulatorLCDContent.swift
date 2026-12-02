import AppKit

func simulatorSym(_ name: String, size: CGFloat = 17, weight: NSFont.Weight = .medium) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight))
}
func simulatorLabel(_ text: String, size: CGFloat = 11, weight: NSFont.Weight = .regular, wrapping: Bool = false) -> NSTextField {
    let l = wrapping ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    return l
}
private func observeA11y(_ observer: Any, _ selector: Selector) {
    NSWorkspace.shared.notificationCenter.addObserver(
        observer, selector: selector, name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
    )
}

/// One material per component, batched by the shared native container.
class SimulatorGlassView: NSView {
    enum Attachment { case none, top, right, bottom }
    let content: NSView
    private let materialContent = NSView(), effect: NSView, solid = NSView()
    private var solidMode = false
    var layoutContent: ((CGRect) -> Void)?
    var cornerRadius: CGFloat = 22 { didSet { updateStyle() } }
    var usesGlass = true { didSet { updateStyle() } }
    var drawsBorder = true { didSet { updateStyle() } }
    var tint: NSColor? { didSet { updateStyle() } }
    var attachment: Attachment = .none { didSet { if attachment != oldValue { needsLayout = true } } }

    var materialFrame: CGRect {
        let o = cornerRadius + 4
        switch attachment {
        case .none: return bounds
        case .top: return CGRect(x: 0, y: -o, width: bounds.width, height: bounds.height + o)
        case .right: return CGRect(x: -o, y: 0, width: bounds.width + o, height: bounds.height)
        case .bottom: return CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height + o)
        }
    }
    func containsVisiblePoint(_ point: CGPoint) -> Bool {
        bounds.contains(point) && NSBezierPath(roundedRect: materialFrame, xRadius: cornerRadius, yRadius: cornerRadius).contains(point)
    }

    init(content: NSView, interactive: Bool = true) {
        self.content = content
        materialContent.addSubview(content)
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            if #available(macOS 27, *) { glass.effectIsInteractive = interactive }
            glass.contentView = materialContent
            effect = glass
        } else {
            let m = NSVisualEffectView()
            m.material = .hudWindow; m.blendingMode = .behindWindow; m.state = .followsWindowActiveState
            m.addSubview(materialContent)
            effect = m
        }
        super.init(frame: .zero)
        wantsLayer = true; clipsToBounds = false; solid.wantsLayer = true
        addSubview(effect); addSubview(solid); setAccessibilityElement(false)
        observeA11y(self, #selector(updateStyle))
        updateStyle()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateStyle() }
    override func resizeSubviews(withOldSize oldSize: NSSize) { super.resizeSubviews(withOldSize: oldSize); needsLayout = true }

    @objc private func updateStyle() {
        let ws = NSWorkspace.shared, radius = min(cornerRadius, min(bounds.width, bounds.height) / 2)
        let opaque = !usesGlass || ws.accessibilityDisplayShouldReduceTransparency
        let owningWindow = window, resp = owningWindow?.firstResponder as? NSView
        let owner = ((resp as? NSTextView)?.delegate as? NSView) ?? resp
        let restore = solidMode != opaque && (owner.map { $0 === content || $0.isDescendant(of: content) } ?? false)
        defer { if restore, let resp { owningWindow?.makeFirstResponder(resp) } }
        effect.isHidden = opaque; solid.isHidden = !opaque
        if solidMode != opaque {
            solidMode = opaque
            if #available(macOS 26, *), let glass = effect as? NSGlassEffectView {
                glass.contentView = opaque ? nil : materialContent
                if opaque { solid.addSubview(materialContent) }
            } else {
                (opaque ? solid : effect).addSubview(materialContent)
            }
        }
        let hc = ws.accessibilityDisplayShouldIncreaseContrast
        effectiveAppearance.performAsCurrentDrawingAppearance {
            solid.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            solid.layer?.cornerRadius = radius
            layer?.cornerRadius = attachment == .none ? radius : 0
            layer?.borderWidth = hc ? 2 : (drawsBorder ? 0.5 : 0)
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(hc ? 0.8 : 0.18).cgColor
        }
        if attachment != .none { clipsToBounds = false; layer?.masksToBounds = false }
        if #available(macOS 26, *), let glass = effect as? NSGlassEffectView {
            glass.cornerRadius = radius; glass.tintColor = tint
        } else {
            effect.wantsLayer = true; effect.layer?.cornerRadius = radius; effect.layer?.masksToBounds = true
        }
    }
    override func layout() {
        super.layout()
        let s = materialFrame
        effect.frame = s; solid.frame = s
        materialContent.frame = CGRect(origin: .zero, size: s.size)
        content.frame = CGRect(x: -s.minX, y: -s.minY, width: bounds.width, height: bounds.height)
        updateStyle()
        layoutContent?(bounds)
    }
}

final class SimulatorLCDContentView: NSView {
    let lcd: NSView, tools: SimulatorToolboxView, deviceAppearance: SimulatorDeviceAppearance
    let body = SimulatorDeviceBodyView(), chrome = SimulatorDeviceChrome()
    private let canvas = NSView(), container: NSView
    private var transitioning = false, turnPrepared = false, turn: SimulatorContainerTurn?, chromeGen: UInt64 = 0
    fileprivate(set) var rotationPresentationAngle: CGFloat = 0
    private(set) var rotationChromeSuppressed = false
    var rotationPresentationDidEnd: (() -> Void)?, reduceMotionOverride: Bool?, lcdSizeLimit: CGSize?
    var screen = CGSize(width: 1, height: 1), screenCornerFraction: CGFloat = 0.08
    var externalToolbar = false, toolsVisible = false, focused = false
    var rotationPresentationActive: Bool { turn?.active == true || turnPrepared }

    var opaqueFrames: [CGRect] {
        var frames = [body.frame]
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            frames += [chrome.handle.frame] + (focused || externalToolbar ? [] : [chrome.controls.frame, chrome.rail.frame])
            if !externalToolbar && !tools.isHidden { frames += tools.clippedGlassFrames.map { tools.convert($0, to: self) } }
        }
        return frames
    }

    init(lcd: NSView, tools: SimulatorToolboxView, appearance: SimulatorDeviceAppearance) {
        self.lcd = lcd; self.tools = tools; self.deviceAppearance = appearance
        body.content.addSubview(lcd)
        if #available(macOS 26, *) {
            let g = NSGlassEffectContainerView(); g.spacing = 12; g.contentView = canvas; container = g
        } else { container = canvas }
        super.init(frame: lcd.frame)
        clipsToBounds = false; addSubview(container); canvas.addSubview(tools)
        [chrome.handle, chrome.controls, chrome.rail, body, chrome.resize].forEach(canvas.addSubview)
        tools.isHidden = true
        observeA11y(self, #selector(motionChanged))
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }
    @objc private func motionChanged() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { cancelRotationPresentation() }
    }

    fileprivate func suppressRotationChrome(_ hidden: Bool, animated: Bool = false) {
        chromeGen &+= 1; let gen = chromeGen
        let groups: [NSView] = [chrome.handle, chrome.controls, chrome.rail, chrome.resize]
        if hidden {
            rotationChromeSuppressed = true; chrome.presentationSuppressed = true
            if let r = window?.firstResponder as? NSView,
               groups.contains(where: { r === $0 || r.isDescendant(of: $0) }) { window?.makeFirstResponder(nil) }
            for g in groups { g.layer?.removeAnimation(forKey: "opacity"); g.alphaValue = 0; g.setAccessibilityHidden(true) }
            return
        }
        let finish = { [weak self] in
            guard let self, self.chromeGen == gen else { return }
            self.rotationChromeSuppressed = false; self.chrome.presentationSuppressed = false
            for g in groups { g.alphaValue = 1; g.setAccessibilityHidden(false) }
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12; ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                groups.forEach { $0.animator().alphaValue = 1 }
            }, completionHandler: finish)
        } else { finish() }
    }

    func prepareRotationPresentation() {
        chrome.closePopovers()
        if turn == nil { turn = SimulatorContainerTurn(self) }
        turnPrepared = turn?.prepare() == true
        if !turnPrepared { suppressRotationChrome(false) }
    }
    func animateRotationPresentation(signedQuarterTurns: Int) {
        guard turnPrepared else { return }
        turnPrepared = false
        let reduced = reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        turn?.start(signedQuarterTurns: signedQuarterTurns, reduceMotion: reduced)
    }
    func cancelRotationPresentation() { turnPrepared = false; turn?.cancel(); suppressRotationChrome(false) }

    func animateTools(_ expanded: Bool, animated: Bool = true, completion: @escaping () -> Void) {
        if externalToolbar || tools.superview !== canvas { toolsVisible = expanded; completion(); return }
        if let r = window?.firstResponder as? NSView,
           r.isDescendant(of: tools) || r === tools || r === window?.fieldEditor(false, for: nil) {
            window?.makeFirstResponder(lcd)
        }
        toolsVisible = expanded; tools.isHidden = false; transitioning = true
        needsLayout = true; layoutSubtreeIfNeeded()
        tools.animateExpansion(expanded, animated: animated) { [weak self] in
            guard let self, self.toolsVisible == expanded else { return }
            self.transitioning = false; self.tools.isHidden = !expanded; completion()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        guard !rotationPresentationActive, bounds.contains(p) else { return nil }
        let children: [NSView] = externalToolbar ? [chrome.resize, chrome.handle, body]
            : [chrome.resize, chrome.handle, chrome.controls, chrome.rail, body, tools]
        for child in children where !child.isHidden && child.isDescendant(of: self) && (!rotationChromeSuppressed || child === body) {
            let local = child.convert(p, from: self), r = child.layer?.cornerRadius ?? 0
            let hit = child === tools ? tools.clippedGlassFrames.contains { $0.contains(local) }
                : (child as? SimulatorGlassView)?.containsVisiblePoint(local)
                ?? NSBezierPath(roundedRect: child.bounds, xRadius: r, yRadius: r).contains(local)
            if hit { return child.hitTest(child.superview!.convert(p, from: self)) }
        }
        return nil
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) { super.resizeSubviews(withOldSize: oldSize); needsLayout = true }

    override func layout() {
        super.layout()
        container.frame = bounds; canvas.frame = bounds
        let showTools = !externalToolbar && tools.superview === canvas && (toolsVisible || transitioning)
        let g = simulatorDeviceLayout(
            in: bounds.size, screen: screen, bezel: deviceAppearance.bezel, toolsVisible: showTools,
            focused: focused, lcdSizeLimit: lcdSizeLimit, externalToolbar: externalToolbar, actionCount: chrome.visibleActionCount
        )
        let lcdR = min(g.lcd.width, g.lcd.height) * screenCornerFraction, attached = !externalToolbar && !toolsVisible && !transitioning
        body.frame = g.body; body.cornerRadius = lcdR + deviceAppearance.bezel; body.usesGlass = chrome.handle.usesGlass
        for (v, edge) in [(chrome.handle, SimulatorGlassView.Attachment.top), (chrome.controls, .right), (chrome.rail, .bottom)] {
            v.drawsBorder = !attached; v.attachment = attached ? edge : .none
        }
        chrome.handle.frame = g.handle; chrome.resize.frame = g.resize; chrome.resize.isHidden = focused
        if !externalToolbar {
            chrome.controls.frame = g.controls; chrome.controls.isHidden = focused
            chrome.rail.frame = g.rail; chrome.rail.isHidden = focused
        }
        lcd.wantsLayer = true; lcd.layer?.cornerRadius = lcdR; lcd.layer?.masksToBounds = true
        body.layoutSubtreeIfNeeded()
        lcd.frame = CGRect(origin: CGPoint(x: deviceAppearance.bezel, y: deviceAppearance.bezel), size: g.lcd.size)
        if !externalToolbar && tools.superview === canvas {
            tools.frame = g.tools; tools.retractionLCD = tools.convert(g.lcd, from: self)
        }
        if #available(macOS 26, *), let glass = container as? NSGlassEffectContainerView { glass.spacing = attached ? 12 : 0 }
    }
}

final class SimulatorDeviceBodyView: SimulatorGlassView {
    private let interior = NSView(), orientationMark = NSView()
    var orientationQuarterTurns = 0 { didSet { needsLayout = true } }
    init(frame: CGRect = .zero) {
        super.init(content: NSView(), interactive: false)
        self.frame = frame; drawsBorder = false
        let bg = NSColor(white: 0.075, alpha: 1).cgColor
        layer?.backgroundColor = bg; interior.wantsLayer = true; interior.layer?.backgroundColor = bg
        orientationMark.wantsLayer = true; orientationMark.layer?.cornerRadius = 1.5
        orientationMark.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.72).cgColor
        orientationMark.setAccessibilityElement(false)
        content.addSubview(interior); content.addSubview(orientationMark)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        interior.frame = bounds.insetBy(dx: 3, dy: 3); interior.layer?.cornerRadius = max(0, cornerRadius - 3)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            orientationMark.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.75).cgColor
        }
        let frames = [CGRect(x: bounds.midX - 9, y: bounds.maxY - 4, width: 18, height: 3),
                      CGRect(x: bounds.maxX - 4, y: bounds.midY - 9, width: 3, height: 18),
                      CGRect(x: bounds.midX - 9, y: 1, width: 18, height: 3),
                      CGRect(x: 1, y: bounds.midY - 9, width: 3, height: 18)]
        orientationMark.frame = frames[(orientationQuarterTurns % 4 + 4) % 4]
    }
}

/// Presentation-only body turn within the common glass hierarchy. Model geometry commits immediately.
private final class SimulatorContainerTurn {
    private struct Pose { var angle: CGFloat = 0, scale: CGFloat = 1, center: CGPoint = .zero }
    weak var content: SimulatorLCDContentView?
    private let stage = NSView(), outgoing = CALayer(), incoming = CALayer()
    private var timer: Timer?, finalFrame = CGRect.zero, finalSize = CGSize.zero, imageSize = CGSize.zero, originalBody = CGRect.zero
    private var from = Pose(), target = Pose(), current = Pose()
    private var start: TimeInterval = 0, duration: TimeInterval = 0.46, reduced = false, staging = false
    var active: Bool { timer != nil || staging }

    init(_ content: SimulatorLCDContentView) {
        self.content = content; stage.wantsLayer = true
        for l in [outgoing, incoming] { l.contentsGravity = .resize; stage.layer?.addSublayer(l) }
    }
    deinit { timer?.invalidate() }
    private func withoutActions(_ work: () -> Void) {
        CATransaction.begin(); CATransaction.setDisableActions(true); work(); CATransaction.commit()
    }
    private func snapshot(_ v: NSView) -> CGImage? {
        v.layoutSubtreeIfNeeded()
        guard let b = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: b); return b.cgImage
    }
    func prepare() -> Bool {
        guard let content, let w = content.window, w.isVisible else { return false }
        content.suppressRotationChrome(true)
        if active {
            tick(); if !active { return prepare() }
            timer?.invalidate(); timer = nil; restore(); from = current; return true
        }
        guard let image = snapshot(content.body) else { return false }
        outgoing.contents = image; originalBody = content.body.bounds; imageSize = originalBody.size
        let origin = w.convertPoint(toScreen: content.body.convert(CGPoint(x: originalBody.midX, y: originalBody.midY), to: nil))
        from = Pose(angle: 0, scale: 1, center: origin); current = from; target = from
        return true
    }
    func start(signedQuarterTurns: Int, reduceMotion: Bool) {
        guard let content, let w = content.window, outgoing.contents != nil else { return }
        finalFrame = w.frame; finalSize = content.bounds.size
        let body = content.body.convert(content.body.bounds, to: content)
        target.center = w.convertPoint(toScreen: content.convert(CGPoint(x: body.midX, y: body.midY), to: nil))
        target.angle += -CGFloat(signedQuarterTurns) * .pi / 2
        while target.angle - current.angle > 2 * .pi { target.angle -= 2 * .pi }
        while target.angle - current.angle < -2 * .pi { target.angle += 2 * .pi }
        let odd = Int((target.angle / (.pi / 2)).rounded()).magnitude % 2 == 1
        target.scale = min(body.width / max(1, odd ? originalBody.height : originalBody.width),
                           body.height / max(1, odd ? originalBody.width : originalBody.height))
        incoming.contents = snapshot(content.body); reduced = reduceMotion; duration = reduced ? 0.14 : 0.46
        let rx = max(originalBody.midX, imageSize.width - originalBody.midX)
        let ry = max(originalBody.midY, imageSize.height - originalBody.midY)
        let r = hypot(rx, ry) * max(from.scale, target.scale)
        let sweep = CGRect(x: min(from.center.x, target.center.x) - r, y: min(from.center.y, target.center.y) - r,
                           width: abs(target.center.x - from.center.x) + r * 2, height: abs(target.center.y - from.center.y) + r * 2)
        let fromRect = CGRect(x: from.center.x - originalBody.midX, y: from.center.y - originalBody.midY,
                              width: imageSize.width, height: imageSize.height)
        let fitted = (reduced ? finalFrame.union(fromRect) : sweep.union(finalFrame)).intersection(w.screen?.visibleFrame ?? sweep)
        staging = true; w.contentView = stage; w.setFrame(fitted, display: false)
        stage.frame = CGRect(origin: .zero, size: w.contentRect(forFrameRect: fitted).size)
        stage.addSubview(content)
        content.frame = CGRect(origin: CGPoint(x: finalFrame.minX - fitted.minX, y: finalFrame.minY - fitted.minY), size: finalSize)
        content.isHidden = true; content.setAccessibilityHidden(true)
        withoutActions {
            outgoing.bounds = CGRect(origin: .zero, size: imageSize)
            outgoing.anchorPoint = CGPoint(x: originalBody.midX / imageSize.width, y: originalBody.midY / imageSize.height)
            incoming.frame = content.body.convert(content.body.bounds, to: content)
                .offsetBy(dx: content.frame.minX, dy: content.frame.minY)
            incoming.opacity = 0
        }
        start = ProcessInfo.processInfo.systemUptime
        timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
        tick()
    }
    private func tick() {
        guard let content, let w = stage.window else { cancel(); return }
        let p = min(1, max(0, (ProcessInfo.processInfo.systemUptime - start) / duration))
        let m = reduced ? p : min(1, p / 0.8), t = CGFloat(m * m * (3 - 2 * m))
        current = Pose(angle: from.angle + (target.angle - from.angle) * t, scale: from.scale + (target.scale - from.scale) * t,
                       center: CGPoint(x: from.center.x + (target.center.x - from.center.x) * t,
                                       y: from.center.y + (target.center.y - from.center.y) * t))
        let pivot = stage.convert(w.convertPoint(fromScreen: current.center), from: nil)
        let a = reduced ? 0 : current.angle, c = abs(cos(a)), s = abs(sin(a))
        let fit = min(1, stage.bounds.width / max(1, (imageSize.width * c + imageSize.height * s) * current.scale),
                         stage.bounds.height / max(1, (imageSize.width * s + imageSize.height * c) * current.scale))
        let scale = current.scale * (1 - (1 - fit) * sin(.pi * t))
        let blend = reduced ? CGFloat(p) : max(0, (CGFloat(p) - 0.8) / 0.2)
        withoutActions {
            outgoing.position = pivot
            outgoing.setAffineTransform(CGAffineTransform(rotationAngle: a).scaledBy(x: scale, y: scale))
            outgoing.opacity = Float(1 - blend); incoming.opacity = Float(blend)
        }
        content.rotationPresentationAngle = current.angle
        if p >= 1 { cancel(restoreChromeAnimated: true) }
    }
    private func restore() {
        guard let content, let w = stage.window else { return }
        content.removeFromSuperview(); w.contentView = content; w.setFrame(finalFrame, display: false)
        content.frame = CGRect(origin: .zero, size: finalSize)
        content.isHidden = false; content.setAccessibilityHidden(false)
        content.needsLayout = true; content.layoutSubtreeIfNeeded(); staging = false
    }
    func cancel(restoreChromeAnimated: Bool = false) {
        timer?.invalidate(); timer = nil; restore(); staging = false
        outgoing.contents = nil; incoming.contents = nil
        content?.suppressRotationChrome(false, animated: restoreChromeAnimated)
        content?.rotationPresentationDidEnd?()
    }
}
