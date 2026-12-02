// focus-overlay: focus glow, measurement guides, and live preview for the target window.
import AppKit
import ScreenCaptureKit
import VideoToolbox

let args = CommandLine.arguments
func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func required(_ name: String) -> String {
    if let v = option(name) { return v }
    FileHandle.standardError.write(Data("usage: focus-overlay [--owner APP] --title WINDOW [--color RRGGBB] --state FILE\n".utf8)); exit(2)
}
let owner = option("--owner"), title = required("--title"), statePath = required("--state")
let accent: NSColor = {
    let v = UInt32((option("--color") ?? "339cff").trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x339cff
    return NSColor(srgbRed: CGFloat(v >> 16 & 0xff) / 255, green: CGFloat(v >> 8 & 0xff) / 255, blue: CGFloat(v & 0xff) / 255, alpha: 1)
}()
let margin: CGFloat = 12, rulerWidth: CGFloat = 16, maxIdle: TimeInterval = 15 * 60, previewTitle = "mac-cu preview", visibleEnough = 0.9

func win<T>(_ w: [String: Any], _ key: CFString) -> T? { w[key as String] as? T }
func onScreenWindows() -> [[String: Any]] { CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [] }
func windowInfo(_ id: CGWindowID) -> [String: Any]? { (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first }
func bounds(of w: [String: Any]) -> CGRect? { (win(w, kCGWindowBounds) as NSDictionary?).flatMap(CGRect.init(dictionaryRepresentation:)) }
func appKitRect(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - r.maxY, width: r.width, height: r.height) }
func findTarget() -> CGWindowID? {
    let mine = onScreenWindows().filter { win($0, kCGWindowLayer) == 0 && (owner == nil || win($0, kCGWindowOwnerName) == owner) }
    return (mine.first { win($0, kCGWindowName) == title } ?? (owner == nil ? nil : mine.first)).flatMap { win($0, kCGWindowNumber) }
}
func visibleFraction(of id: CGWindowID, in rect: CGRect) -> Double {
    let covers = onScreenWindows().prefix { win($0, kCGWindowNumber) != id }.compactMap { w -> CGRect? in
        guard win(w, kCGWindowLayer) == 0, (win(w, kCGWindowAlpha) ?? 1.0) > 0, win(w, kCGWindowOwnerName) != "focus-overlay",
              let f = bounds(of: w), f.width > 40, f.height > 40 else { return nil }; return f
    }
    let s = 12, vis = (0..<(s * s)).filter { i in
        let pt = CGPoint(x: rect.minX + rect.width * (Double(i % s) + 0.5) / Double(s), y: rect.minY + rect.height * (Double(i / s) + 0.5) / Double(s))
        return !covers.contains { $0.contains(pt) }
    }.count
    return Double(vis) / Double(s * s)
}
func withoutActions(_ body: () -> Void) { CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }; body() }
func layerPoint(_ pt: CGPoint, window: CGRect, in area: CGRect) -> CGPoint {
    CGPoint(x: area.minX + (pt.x - window.minX) / window.width * area.width, y: area.maxY - (pt.y - window.minY) / window.height * area.height)
}
func layerRect(_ r: CGRect, window: CGRect, in area: CGRect) -> CGRect {
    let tl = layerPoint(r.origin, window: window, in: area), br = layerPoint(CGPoint(x: r.maxX, y: r.maxY), window: window, in: area)
    return CGRect(x: tl.x, y: br.y, width: br.x - tl.x, height: tl.y - br.y)
}
func styleLayer(_ l: CALayer, bg: NSColor? = nil, border: NSColor? = nil, width: CGFloat = 0, radius: CGFloat = 0, mask: Bool = false) {
    l.backgroundColor = bg?.cgColor; l.borderColor = border?.cgColor; l.borderWidth = width; l.cornerRadius = radius; l.masksToBounds = mask
}
func makeShape(fill: NSColor? = nil, stroke: NSColor? = nil, width: CGFloat = 1,
               shadow: (NSColor?, Float, CGFloat)? = nil, path: CGPath? = nil, hidden: Bool = false) -> CAShapeLayer {
    let l = CAShapeLayer(); l.fillColor = fill?.cgColor; l.strokeColor = stroke?.cgColor; l.lineWidth = width; l.path = path; l.isHidden = hidden
    if let (color, op, r) = shadow { if let color { l.shadowColor = color.cgColor }; l.shadowOpacity = op; l.shadowRadius = r; l.shadowOffset = .zero }
    return l
}
func makePointer() -> CAShapeLayer {
    let p = CGMutablePath()
    p.addLines(between: [(0, 0), (0, -15), (4, -11.5), (7, -18), (9.5, -17), (6.5, -10.5), (11, -10.5)].map { CGPoint(x: $0.0, y: $0.1) })
    p.closeSubpath(); return makeShape(fill: .white, stroke: .black, width: 1, shadow: (nil, 0.4, 2), path: p, hidden: true)
}
func makeLabel(boxed: Bool = true) -> CATextLayer {
    let l = CATextLayer(); l.contentsScale = NSScreen.main?.backingScaleFactor ?? 2; l.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
    l.fontSize = 10; l.foregroundColor = NSColor.white.cgColor; l.alignmentMode = boxed ? .center : .left
    if boxed { styleLayer(l, bg: NSColor.black.withAlphaComponent(0.78), border: accent, width: 1, radius: 3) }; return l
}
func place(_ ptr: CAShapeLayer, at pt: CGPoint?, window: CGRect, in area: CGRect) {
    withoutActions { guard let pt, window.contains(pt) else { return ptr.isHidden = true }; ptr.position = layerPoint(pt, window: window, in: area); ptr.isHidden = false }
}
func fit<L: CALayer>(_ layers: inout [L], count: Int, in parent: CALayer, make: () -> L) {
    while layers.count < count { let l = make(); parent.addSublayer(l); layers.append(l) }
    while layers.count > count { layers.removeLast().removeFromSuperlayer() }
}
func readRecord(_ folder: String, pid: pid_t?, maxAge: TimeInterval) -> [String: Any]? {
    guard let pid, let data = FileManager.default.contents(atPath: NSTemporaryDirectory() + "\(folder)/\(pid).json"),
          let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let t = r["time"] as? Double, Date().timeIntervalSince1970 - t < maxAge else { return nil }; return r
}
func makePanel(_ type: NSPanel.Type = NSPanel.self, rect: NSRect = .zero, level: NSWindow.Level, shadow: Bool,
               behavior: NSWindow.CollectionBehavior, title: String? = nil, movable: Bool = false, ignoresMouse: Bool = false) -> NSPanel {
    let p = type.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = shadow; p.level = level; p.collectionBehavior = behavior
    p.ignoresMouseEvents = ignoresMouse; p.isMovableByWindowBackground = movable
    if let title { p.title = title; p.hidesOnDeactivate = false; p.becomesKeyOnlyIfNeeded = true }; return p
}

final class GlowView: NSView {
    private let ring = makeShape(stroke: accent, width: 3, shadow: (accent, 0.9, 8)), captionBox = CALayer(), caption = CATextLayer()
    private let rulerBands = makeShape(fill: NSColor.black.withAlphaComponent(0.6)), rulerTicks = makeShape(stroke: .white, width: 1)
    let pointer = makePointer()
    private var boxes: [CAShapeLayer] = [], labels: [CATextLayer] = [], rulerLabels: [CATextLayer] = []

    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let p = CABasicAnimation(keyPath: "opacity"); p.fromValue = 1; p.toValue = 0.5; p.duration = 1.2; p.autoreverses = true; p.repeatCount = .infinity
            ring.add(p, forKey: "pulse")
        }
        styleLayer(captionBox, bg: NSColor.black.withAlphaComponent(0.78), border: accent, width: 1.5, radius: 9)
        captionBox.isHidden = true; caption.contentsScale = NSScreen.main?.backingScaleFactor ?? 2; caption.isWrapped = true
        captionBox.addSublayer(caption); [ring, pointer, captionBox, rulerBands, rulerTicks].forEach { layer?.addSublayer($0) }
    }
    required init?(coder: NSCoder) { nil }

    func showGuides(_ guides: [(number: Int, rect: CGRect)]?, window: CGRect) {
        withoutActions {
            let area = bounds.insetBy(dx: margin, dy: margin), guides = guides ?? []
            [rulerBands, rulerTicks].forEach { $0.isHidden = guides.isEmpty }
            fit(&boxes, count: guides.count, in: layer!) { makeShape(stroke: accent, width: 1.5) }
            fit(&labels, count: guides.count, in: layer!) { makeLabel() }
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .semibold)]
            for (i, g) in guides.enumerated() {
                let r = layerRect(g.rect, window: window, in: area), text = "\(g.number)"
                boxes[i].path = CGPath(rect: r, transform: nil)
                let w = ceil((text as NSString).size(withAttributes: attrs).width) + 8
                labels[i].frame = CGRect(x: max(r.minX, area.minX + rulerWidth), y: r.maxY + 14 > area.maxY - rulerWidth ? r.maxY - 14 : r.maxY, width: w, height: 14)
                labels[i].string = text
            }
            guard !guides.isEmpty else { return fit(&rulerLabels, count: 0, in: layer!) { makeLabel(boxed: false) } }
            let bands = CGMutablePath(), ticks = CGMutablePath()
            bands.addRect(CGRect(x: area.minX, y: area.maxY - rulerWidth, width: area.width, height: rulerWidth))
            bands.addRect(CGRect(x: area.minX, y: area.minY, width: rulerWidth, height: area.height - rulerWidth))
            rulerBands.path = bands
            var numbers: [(String, CGRect)] = []
            for horiz in [true, false] {
                for step in stride(from: 50, to: Int(horiz ? window.width : window.height), by: 50) {
                    let long = step % 100 == 0, len: CGFloat = long ? 12 : 6
                    let at = layerPoint(CGPoint(x: window.minX + (horiz ? CGFloat(step) : 0), y: window.minY + (horiz ? 0 : CGFloat(step))), window: window, in: area)
                    ticks.move(to: at); ticks.addLine(to: CGPoint(x: at.x + (horiz ? 0 : len), y: at.y - (horiz ? len : 0)))
                    if long { numbers.append(("\(step)", CGRect(x: at.x + (horiz ? 2 : 1), y: at.y - 14, width: 30, height: 12))) }
                }
            }
            rulerTicks.path = ticks; fit(&rulerLabels, count: numbers.count, in: layer!) { makeLabel(boxed: false) }
            for (i, item) in numbers.enumerated() { rulerLabels[i].frame = item.1; rulerLabels[i].string = item.0 }
        }
    }

    func show(goal: String, step: String?) {
        withoutActions {
            guard let step else { return captionBox.isHidden = true }
            let para = NSMutableParagraphStyle(); para.alignment = .center; para.lineBreakMode = .byTruncatingTail
            let text = NSMutableAttributedString()
            if !goal.isEmpty { text.append(NSAttributedString(string: goal + "\n", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.white.withAlphaComponent(0.75)])) }
            text.append(NSAttributedString(string: step, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]))
            text.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: text.length))
            let sz = text.boundingRect(with: NSSize(width: max(bounds.width - 2 * margin - 40, 80), height: 120), options: [.usesLineFragmentOrigin]).size
            let box = NSSize(width: ceil(sz.width) + 24, height: ceil(sz.height) + 12)
            captionBox.frame = NSRect(x: bounds.midX - box.width / 2, y: margin + 14, width: box.width, height: box.height)
            caption.frame = captionBox.bounds.insetBy(dx: 12, dy: 6); caption.string = text; captionBox.isHidden = false
        }
    }
    override func layout() {
        super.layout(); ring.frame = bounds
        ring.path = CGPath(roundedRect: bounds.insetBy(dx: margin - 1.5, dy: margin - 1.5), cornerWidth: 14, cornerHeight: 14, transform: nil)
    }
}

final class UnconstrainedPanel: NSPanel { override func constrainFrameRect(_ r: NSRect, to s: NSScreen?) -> NSRect { r } }
final class FirstClickButton: NSButton { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
final class ClickableView: NSView {
    var onClick: () -> Void = {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool { onClick(); return true }
    override func mouseDown(with event: NSEvent) {
        let start = event.locationInWindow
        while let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            if next.type == .leftMouseUp { return onClick() }
            if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) > 3 { return window?.performDrag(with: event) ?? () }
        }
    }
}

func bringToFront(_ id: CGWindowID) {
    guard let target = windowInfo(id), let pid: pid_t = win(target, kCGWindowOwnerPID) else { return }
    let frame = bounds(of: target), name: String? = win(target, kCGWindowName), axApp = AXUIElementCreateApplication(pid)
    func attr(_ el: AXUIElement, _ k: String) -> CFTypeRef? { var v: CFTypeRef?; AXUIElementCopyAttributeValue(el, k as CFString, &v); return v }
    func axFrame(_ w: AXUIElement) -> CGRect? {
        var o = CGPoint.zero, s = CGSize.zero
        guard let p = attr(w, kAXPositionAttribute), let sz = attr(w, kAXSizeAttribute),
              AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(sz as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: o, size: s)
    }
    let windows = attr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    if let match = windows.first(where: { frame != nil && axFrame($0) == frame }) ?? windows.first(where: { name != nil && attr($0, kAXTitleAttribute) as? String == name }) {
        AXUIElementSetAttributeValue(match, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(match, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
    NSRunningApplication(processIdentifier: pid)?.activate()
}

final class Preview: NSObject, SCStreamOutput, SCStreamDelegate {
    static let width: CGFloat = 280, header: CGFloat = 28
    let windowID: CGWindowID, panel: NSPanel, image = CALayer(), pointer = makePointer()
    let message = NSTextField(wrappingLabelWithString: ""), label = NSTextField(labelWithString: "")
    let name = owner.map { $0 == title ? title : "\($0) — \(title)" } ?? title
    var stream: SCStream?, starting = false, placedOrigin: NSPoint?, dismissed = false

    init(windowID: CGWindowID, aspect: CGFloat) {
        self.windowID = windowID
        let imageH = min(max(Preview.width * aspect, 90), 240), size = NSSize(width: Preview.width, height: imageH + Preview.header), rect = NSRect(origin: .zero, size: size)
        panel = makePanel(rect: rect, level: .floating, shadow: true, behavior: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle], title: previewTitle, movable: true)
        super.init()
        let bg = NSVisualEffectView(frame: rect); bg.material = .hudWindow; bg.blendingMode = .behindWindow; bg.state = .active; bg.wantsLayer = true
        if let l = bg.layer { styleLayer(l, border: accent, width: 1.5, radius: 10, mask: true) }; panel.contentView = bg
        label.stringValue = name; label.font = .systemFont(ofSize: 11, weight: .medium); label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 10, y: size.height - Preview.header + 7, width: size.width - 44, height: 15)
        let close = FirstClickButton(frame: NSRect(x: size.width - 28, y: size.height - Preview.header + 4, width: 22, height: 20))
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "미리보기 닫기"); close.isBordered = false
        close.contentTintColor = .secondaryLabelColor; close.toolTip = "미리보기 닫기"; close.target = self; close.action = #selector(closeClicked)
        let imageView = ClickableView(frame: NSRect(x: 6, y: 6, width: size.width - 12, height: imageH - 6))
        imageView.onClick = { bringToFront(windowID) }; imageView.toolTip = "클릭하면 이 창으로 이동합니다"; imageView.wantsLayer = true
        let box = imageView.bounds, fitted = aspect > box.height / box.width ? NSSize(width: box.height / aspect, height: box.height) : NSSize(width: box.width, height: box.width * aspect)
        image.frame = NSRect(x: box.midX - fitted.width / 2, y: box.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
        image.contentsGravity = .resize; styleLayer(image, radius: 14, mask: true); [image, pointer].forEach { imageView.layer?.addSublayer($0) }
        imageView.setAccessibilityElement(true); imageView.setAccessibilityRole(.button); imageView.setAccessibilityLabel("\(name) 창으로 이동")
        message.font = .systemFont(ofSize: 11); message.textColor = .secondaryLabelColor; message.alignment = .center; message.frame = imageView.frame.insetBy(dx: 12, dy: 12)
        [label, close, message, imageView].forEach(bg.addSubview)
    }

    func show(step: String?) { let t = step.map { "\($0) — \(name)" } ?? name; if label.stringValue != t { label.stringValue = t } }
    @objc func closeClicked() { dismissed = true; hide() }
    func otherPreviews(olderOnly: Bool = false) -> [NSRect] {
        let me = getpid()
        return onScreenWindows().compactMap { w in
            guard win(w, kCGWindowName) == previewTitle, let pid: pid_t = win(w, kCGWindowOwnerPID), olderOnly ? pid < me : pid != me else { return nil }
            return bounds(of: w).map(appKitRect)
        }
    }
    func show() {
        guard !dismissed else { return }
        if !panel.isVisible { if placedOrigin == nil || panel.frame.origin == placedOrigin { place() }; panel.orderFrontRegardless() }
        else if panel.frame.origin == placedOrigin && otherPreviews(olderOnly: true).contains(where: { $0.intersects(panel.frame) }) { place() }
        startStream()
    }
    func hide() { panel.orderOut(nil); stream?.stopCapture { _ in }; stream = nil }
    func place() {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let others = otherPreviews(), size = panel.frame.size, x = screen.maxX - size.width - 16
        let free = ([screen.minY + 16] + others.map { $0.maxY + 12 }).sorted().first { y in
            y + size.height <= screen.maxY && !others.contains { $0.intersects(NSRect(x: x, y: y, width: size.width, height: size.height)) }
        }
        let origin = NSPoint(x: x, y: free ?? screen.maxY - size.height); panel.setFrameOrigin(origin); placedOrigin = origin
    }
    func startStream() {
        guard stream == nil, !starting else { return }; starting = true
        let size = image.bounds.size, scale = panel.backingScaleFactor
        Task { @MainActor in
            defer { starting = false }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let window = content.windows.first(where: { $0.windowID == windowID }) else { return }
                let cfg = SCStreamConfiguration(), fit = min(size.width / window.frame.width, size.height / window.frame.height)
                cfg.width = max(Int(window.frame.width * fit * scale), 1); cfg.height = max(Int(window.frame.height * fit * scale), 1)
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 5); cfg.showsCursor = false; cfg.backgroundColor = .clear; cfg.shouldBeOpaque = false
                let newStream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg, delegate: self)
                try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main); try await newStream.startCapture(); message.stringValue = ""
                if panel.isVisible { stream = newStream } else { try? await newStream.stopCapture() }
            } catch { message.stringValue = "미리보기를 표시할 수 없습니다. 이 터미널 앱의 화면 기록 권한을 확인하세요." }
        }
    }
    func stream(_ s: SCStream, didOutputSampleBuffer buf: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = buf.imageBuffer,
              let infos = CMSampleBufferGetSampleAttachmentsArray(buf, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = infos.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete else { return }
        var frame: CGImage?; VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &frame); image.contents = frame
    }
    func stream(_ s: SCStream, didStopWithError error: Error) { DispatchQueue.main.async { if self.stream === s { self.stream = nil } } }
}

final class Overlay: NSObject {
    let panel = makePanel(UnconstrainedPanel.self, level: .normal, shadow: false, behavior: [.ignoresCycle, .fullScreenAuxiliary, .transient], ignoresMouse: true)
    var target: CGWindowID?, preview: Preview?, waitedTicks = 0, ticks = 0
    override init() {
        panel.contentView = GlowView(frame: .zero); super.init()
        Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in self?.tick() }
    }
    func tick() {
        guard let m = (try? FileManager.default.attributesOfItem(atPath: statePath))?[.modificationDate] as? Date, Date().timeIntervalSince(m) < maxIdle else { exit(0) }
        if target == nil { target = findTarget(); if target == nil { waitedTicks += 1; if waitedTicks > 100 { exit(0) }; return } }
        guard let id = target, let info = windowInfo(id), let rect = bounds(of: info) else { exit(0) }
        ticks += 1; let onScreen = win(info, kCGWindowIsOnscreen) == true
        if onScreen {
            let f = appKitRect(rect).insetBy(dx: -margin, dy: -margin)
            if panel.frame != f { panel.setFrame(f, display: true) }; panel.order(.above, relativeTo: Int(id))
        } else { panel.orderOut(nil) }
        guard ticks % 4 == 1 else { return }
        if preview == nil { preview = Preview(windowID: id, aspect: rect.height / max(rect.width, 1)) }
        if !onScreen || visibleFraction(of: id, in: rect) < visibleEnough { preview?.show() } else { preview?.hide() }
        let pid: pid_t? = win(info, kCGWindowOwnerPID), cursor = readRecord("mac-cu-cursor", pid: pid, maxAge: 5)
        let point = (cursor?["x"] as? Double).flatMap { x in (cursor?["y"] as? Double).map { CGPoint(x: x, y: $0) } }
        let status = readRecord("mac-cu-status", pid: pid, maxAge: 6), step = status?["step"] as? String
        let guides = (readRecord("mac-cu-guides", pid: pid, maxAge: 8)?["boxes"] as? [[String: Double]])?.compactMap { b -> (Int, CGRect)? in
            guard let n = b["n"], let x = b["x"], let y = b["y"], let w = b["w"], let h = b["h"] else { return nil }
            return (Int(n), CGRect(x: x, y: y, width: w, height: h))
        }
        if let glow = panel.contentView as? GlowView {
            place(glow.pointer, at: point, window: rect, in: glow.bounds.insetBy(dx: margin, dy: margin))
            glow.show(goal: status?["goal"] as? String ?? "", step: step); glow.showGuides(guides, window: rect)
        }
        if let preview { place(preview.pointer, at: point, window: rect, in: preview.image.frame); preview.show(step: step) }
    }
}

let app = NSApplication.shared; app.setActivationPolicy(.accessory)
let overlay = Overlay(); signal(SIGTERM) { _ in exit(0) }; app.run()
