// Measurement guides (drawGuides) and permission drag-to-list panels (AccessibilityGuide).
import AppKit
import ApplicationServices

struct GuideBox { let number: Int; let rect: CGRect }
let maxGuideBoxes = 50
private let rulerWidth: CGFloat = 18, magenta = CGColor(srgbRed: 1, green: 0x2d / 255, blue: 0x95 / 255, alpha: 1)

func guideBoxes(_ frames: [CGRect?], within area: CGRect, numbers: [Int]? = nil) -> [GuideBox] {
    frames.enumerated().compactMap { n, r in
        guard let r, r.width > 0, r.height > 0, r.width * r.height <= area.width * area.height * 0.9 else { return nil }
        return GuideBox(number: numbers?[n] ?? n, rect: r)
    }
}
func pixelRect(_ r: CGRect, window w: CGRect, scale s: CGFloat) -> CGRect {
    CGRect(x: (r.minX - w.minX) * s, y: (r.minY - w.minY) * s, width: r.width * s, height: r.height * s)
}
func guideSuffix(_ r: CGRect) -> String { " @\(Int(r.minX.rounded())),\(Int(r.minY.rounded())) \(Int(r.width.rounded()))×\(Int(r.height.rounded()))" }

func drawGuides(on image: CGImage, boxes: [GuideBox]) -> CGImage {
    let w = CGFloat(image.width), h = CGFloat(image.height)
    guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    ctx.translateBy(x: 0, y: h); ctx.scaleBy(x: 1, y: -1); ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    let fill = { (r: CGRect, c: CGColor) in ctx.setFillColor(c); ctx.fill(r) }
    let makeLine = { (s: String, sz: CGFloat) in
        CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName("Helvetica" as CFString, sz, nil),
            kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor.white]))
    }
    let draw = { (l: CTLine, p: CGPoint) in ctx.textPosition = p; CTLineDraw(l, ctx) }
    let textW = { (l: CTLine) in CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) }

    let light = CGColor(gray: 1, alpha: 0.4), dark = CGColor(gray: 0, alpha: 0.4), band = CGColor(gray: 0, alpha: 0.6)
    for horiz in [true, false] {
        for v in stride(from: 100, to: Int(horiz ? w : h), by: 100) {
            let c = CGFloat(v)
            fill(horiz ? CGRect(x: c, y: 0, width: 1, height: h) : CGRect(x: 0, y: c, width: w, height: 1), light)
            fill(horiz ? CGRect(x: c + 1, y: 0, width: 1, height: h) : CGRect(x: 0, y: c + 1, width: w, height: 1), dark)
        }
    }
    fill(CGRect(x: 0, y: 0, width: w, height: rulerWidth), band)
    fill(CGRect(x: 0, y: rulerWidth, width: rulerWidth, height: h - rulerWidth), band)
    for horiz in [true, false] {
        for v in stride(from: 50, to: Int(horiz ? w : h), by: 50) {
            let long = v % 100 == 0, off: CGFloat = long ? 6 : 12, c = CGFloat(v)
            fill(horiz ? CGRect(x: c, y: off, width: 1, height: rulerWidth - off)
                       : CGRect(x: off, y: c, width: rulerWidth - off, height: 1), .white)
            guard long else { continue }
            let label = makeLine("\(v)", 10)
            if horiz { draw(label, CGPoint(x: c + 3, y: 12)) }
            else { ctx.saveGState(); ctx.translateBy(x: 12, y: c + 3 + textW(label)); ctx.rotate(by: -.pi / 2); draw(label, .zero); ctx.restoreGState() }
        }
    }
    ctx.setStrokeColor(magenta); ctx.setLineWidth(1)
    for box in boxes {
        let r = CGRect(x: box.rect.minX.rounded(), y: box.rect.minY.rounded(), width: max(box.rect.width.rounded(), 1), height: max(box.rect.height.rounded(), 1))
        ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
        let label = makeLine("\(box.number)", 9), sz = CGSize(width: textW(label) + 4, height: 11)
        let o = CGPoint(x: max(r.minX, rulerWidth), y: r.minY - sz.height < rulerWidth ? r.minY : r.minY - sz.height)
        fill(CGRect(origin: o, size: sz), magenta); draw(label, CGPoint(x: o.x + 2, y: o.y + 9))
    }
    return ctx.makeImage() ?? image
}

// MARK: - Permission guide

func selfProcess(_ arguments: [String]) -> Process {
    let p = Process(); p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]); p.arguments = arguments
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; return p
}

enum Permission: String {
    case accessibility = "--accessibility-guide", screenRecording = "--screen-recording-guide"
    var settings: URL { URL(string: "x-apple.systempreferences:com.apple.preference.security?" + (self == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"))! }
    var isGranted: Bool {
        if self == .accessibility { return AXIsProcessTrusted() }
        let check = selfProcess(["--check-screen-recording"]); guard (try? check.run()) != nil else { return false }
        check.waitUntilExit(); return check.terminationStatus == 0
    }
}

func parentApps() -> [URL] {
    var apps: [URL] = [], pid = getppid()
    while pid > 1 {
        var buf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
            let path = String(cString: buf)
            if !path.contains(".framework/"), let r = path.range(of: ".app/Contents/MacOS/", options: .backwards) {
                apps.append(URL(fileURLWithPath: String(path[..<r.lowerBound]) + ".app"))
            }
        }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.size, mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { break }
        pid = info.kp_eproc.e_ppid
    }
    return apps
}
func hasIcon(_ app: URL) -> Bool { let i = Bundle(url: app)?.infoDictionary; return i?["CFBundleIconFile"] != nil || i?["CFBundleIconName"] != nil }
func showPermissionGuide(_ permission: Permission) {
    let apps = Bundle.main.bundleIdentifier == daemonBundleID ? [Bundle.main.bundleURL] : parentApps()
    try? selfProcess([permission.rawValue] + [apps.first, apps.first(where: hasIcon) ?? apps.first].compactMap { $0?.path }).run()
}

final class AppIconView: NSImageView, NSDraggingSource {
    var app: URL!
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: app as NSURL); item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { .copy }
}
final class FirstMouseButton: NSButton { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }

final class AccessibilityGuide: NSObject {
    static let size = NSSize(width: 400, height: 96)
    let panel = NSPanel(contentRect: NSRect(origin: .zero, size: AccessibilityGuide.size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let icon = AppIconView(), title = makeLabel(size: 14, weight: .bold)
    let detail = makeLabel(color: .secondaryLabelColor, wrap: true), ghost = CALayer()
    let started = Date(), permission: Permission; var timer: Timer?, checks = 0

    init(_ permission: Permission, app: URL, iconApp: URL) {
        self.permission = permission; super.init()
        let size = Self.size, frame = NSRect(origin: .zero, size: size)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true; panel.level = .floating
        panel.hidesOnDeactivate = false; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let bg = NSVisualEffectView(frame: frame)
        bg.material = .hudWindow; bg.blendingMode = .behindWindow; bg.state = .active
        bg.wantsLayer = true; bg.layer?.cornerRadius = 12; bg.layer?.masksToBounds = true; panel.contentView = bg

        let name = FileManager.default.displayName(atPath: app.path), image = NSWorkspace.shared.icon(forFile: iconApp.path)
        icon.frame = NSRect(x: 20, y: 18, width: 60, height: 60); icon.image = image; icon.app = app
        icon.setAccessibilityLabel(name); icon.toolTip = app.path
        let ghostView = NSView(frame: frame); ghostView.wantsLayer = true
        ghost.frame = icon.frame; ghost.contents = image; ghost.contentsGravity = .resizeAspect
        ghost.contentsScale = NSScreen.main?.backingScaleFactor ?? 2; ghost.opacity = 0
        let rise = CABasicAnimation(keyPath: "position.y"); rise.byValue = 70
        let fade = CAKeyframeAnimation(keyPath: "opacity"); fade.values = [0, 0.8, 0.8, 0]; fade.keyTimes = [0, 0.15, 0.6, 1]
        let move = CAAnimationGroup(); move.animations = [rise, fade]; move.duration = 1.4; move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let loop = CAAnimationGroup(); loop.animations = [move]; loop.duration = 2.2; loop.repeatCount = .infinity
        ghost.add(loop, forKey: "drag"); ghostView.layer?.addSublayer(ghost)

        title.frame = NSRect(x: 96, y: 52, width: 268, height: 22); title.stringValue = "Drag “\(name)” into the list above"; title.lineBreakMode = .byTruncatingMiddle
        detail.frame = NSRect(x: 96, y: 12, width: 284, height: 38); detail.isSelectable = false
        detail.stringValue = permission == .accessibility
            ? "mac-cu needs the Accessibility permission for this app. If it is in the list already, turn it on."
            : "mac-cu needs Screen Recording for this app, for screenshots. If it is in the list already, turn it on."
        let close = FirstMouseButton(title: "✕", target: self, action: #selector(finish))
        close.isBordered = false; close.setAccessibilityLabel("Close"); close.frame = NSRect(x: size.width - 30, y: size.height - 30, width: 22, height: 22)
        [icon, title, detail, ghostView, close].forEach(bg.addSubview)

        NSWorkspace.shared.open(permission.settings); place(); panel.orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
    }

    func place() {
        let size = Self.size; guard let screen = NSScreen.screens.first else { return }
        var origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 40)
        if let s = settingsWindow() {
            let top = screen.frame.height - s.minY, bottom = top - s.height
            origin = NSPoint(x: s.midX - size.width / 2, y: bottom - size.height - 8)
            if let vis = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: s.midX, y: top - 1)) })?.visibleFrame,
               origin.y < vis.minY { origin.y = bottom + 16 }
        }
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }
    func settingsWindow() -> CGRect? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list where w[kCGWindowOwnerPID as String] as? pid_t == pid && w[kCGWindowLayer as String] as? Int == 0 {
            if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.height > 100 { return r }
        }
        return nil
    }
    func tick() {
        checks += 1
        if (permission == .accessibility || checks % 4 == 0) && permission.isGranted {
            timer?.invalidate(); ghost.removeAllAnimations(); title.stringValue = "Allowed"
            detail.stringValue = permission == .accessibility ? "mac-cu can use apps now. Try the request again."
                : "If macOS asks to quit and reopen the app, do it. Then try the request again."
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { exit(0) }; return
        }
        if Date().timeIntervalSince(started) > 600 { finish() }; place()
    }
    @objc func finish() { exit(0) }
}

func runPermissionGuide(_ permission: Permission, app: URL?, iconApp: URL?) -> Never {
    guard let app else { NSWorkspace.shared.open(permission.settings); exit(0) }
    NSApplication.shared.setActivationPolicy(.accessory)
    withExtendedLifetime(AccessibilityGuide(permission, app: app, iconApp: iconApp ?? app)) { NSApplication.shared.run() }
    exit(0)
}

/// Scale a capture to `size` points and encode it as JPEG, drawing element guides when given.
func jpegBase64(_ cgImage: CGImage, size: CGSize, guides: [GuideBox]? = nil) throws -> String {
    guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        throw ToolError("The screenshot could not be made smaller.")
    }
    ctx.interpolationQuality = .high; ctx.draw(cgImage, in: CGRect(origin: .zero, size: size))
    guard let scaled = ctx.makeImage(),
          let jpeg = NSBitmapImageRep(cgImage: guides.map { drawGuides(on: scaled, boxes: $0) } ?? scaled)
              .representation(using: .jpeg, properties: [.compressionFactor: guides == nil ? 0.7 : 0.8]) else {
        throw ToolError("The screenshot could not be made smaller.")
    }
    return jpeg.base64EncodedString()
}
