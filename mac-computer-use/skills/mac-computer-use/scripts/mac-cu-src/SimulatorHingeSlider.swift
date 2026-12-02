import AppKit

/// One focus stop and one AX slider. Tick labels are painted hit regions, not child controls.
final class SimulatorHingeSlider: NSSlider {
    static let minimumControlSize = NSSize(width: 204, height: 92), majorAngles: [Double] = [0, 90, 180]
    var onDismiss: (() -> Void)?, onPreview: ((Double) -> Void)?, onCommit: ((Double) -> Void)?
    private var pointerAdjustment: (originalValue: Double, horizontalOffset: CGFloat)?
    var isAdjusting: Bool { pointerAdjustment != nil }

    override init(frame frameRect: NSRect) { super.init(frame: frameRect); configure() }
    required init?(coder: NSCoder) { super.init(coder: coder); configure() }
    private func configure() {
        minValue = 0; maxValue = 180; numberOfTickMarks = 3; allowsTickMarkValuesOnly = false
        altIncrementValue = 10; isContinuous = true; focusRingType = .exterior
        setAccessibilityElement(true); setAccessibilityLabel("접기 각도")
        setAccessibilityHelp(
            "0~180도. 방향키 1도, Shift-방향키 10도. Home 0도, End 180도. Page Up/Down으로 주요 눈금 선택. 0·90·180도 눈금 클릭 또는 드래그로 1도 조절."
        )
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 264, height: 92) }
    override var acceptsFirstResponder: Bool { isEnabled }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override var doubleValue: Double {
        get { super.doubleValue }
        set {
            let old = super.doubleValue
            super.doubleValue = Self.normalizedAngle(newValue); needsDisplay = true
            if old != super.doubleValue { NSAccessibility.post(element: self, notification: .valueChanged) }
        }
    }
    override var isEnabled: Bool { didSet { if !isEnabled { pointerAdjustment = nil }; needsDisplay = true } }

    static func normalizedAngle(_ value: Double) -> Double { value.isFinite ? min(180, max(0, value.rounded())) : 0 }
    var trackInteractionRect: NSRect { NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 44) }
    private var tickTargetWidth: CGFloat { min(68, bounds.width / 3) }
    private var trackStartX: CGFloat { bounds.minX + tickTargetWidth / 2 }
    private var trackEndX: CGFloat { bounds.maxX - tickTargetWidth / 2 }
    private var trackY: CGFloat { bounds.minY + 22 }

    func point(for angle: Double) -> NSPoint {
        NSPoint(x: trackStartX + CGFloat(Self.normalizedAngle(angle) / 180) * (trackEndX - trackStartX), y: trackY)
    }
    func angle(for point: NSPoint) -> Double {
        guard point.x.isFinite, trackEndX > trackStartX else { return 0 }
        return Self.normalizedAngle(Double((point.x - trackStartX) / (trackEndX - trackStartX)) * 180)
    }
    func tickHitRect(for angle: Double) -> NSRect {
        guard Self.majorAngles.contains(angle) else { return .zero }
        return NSRect(x: point(for: angle).x - tickTargetWidth / 2, y: bounds.minY + 44, width: tickTargetWidth, height: 48)
    }
    func exactTick(at point: NSPoint) -> Double? { Self.majorAngles.first { tickHitRect(for: $0).contains(point) } }

    @discardableResult
    func beginAdjustment(at point: NSPoint) -> Bool {
        guard isEnabled, pointerAdjustment == nil,
              trackInteractionRect.contains(point) || exactTick(at: point) != nil else { return false }
        let original = doubleValue, tick = exactTick(at: point), c = self.point(for: original)
        let holdsThumb = tick == nil && NSRect(x: c.x - 22, y: c.y - 22, width: 44, height: 44).contains(point)
        let initial = tick ?? (holdsThumb ? original : angle(for: point))
        pointerAdjustment = (original, (tick != nil || holdsThumb) ? point.x - self.point(for: initial).x : 0)
        preview(initial); needsDisplay = true; return true
    }
    func continueAdjustment(at point: NSPoint) {
        guard isEnabled, let adj = pointerAdjustment else { return }
        preview(angle(for: NSPoint(x: point.x - adj.horizontalOffset, y: point.y)))
    }
    func endAdjustment() {
        guard isEnabled, pointerAdjustment != nil else { return }
        pointerAdjustment = nil; needsDisplay = true; onCommit?(doubleValue)
    }
    func cancelAdjustment() {
        guard let adj = pointerAdjustment else { return }
        pointerAdjustment = nil; preview(adj.originalValue); needsDisplay = true
    }
    private func preview(_ value: Double) {
        let v = Self.normalizedAngle(value)
        guard doubleValue != v else { return }
        doubleValue = v; onPreview?(doubleValue)
    }
    private func applyDiscreteValue(_ value: Double) {
        guard isEnabled, pointerAdjustment == nil else { return }
        let v = Self.normalizedAngle(value)
        guard v != doubleValue else { return }
        preview(v); if isEnabled { onCommit?(doubleValue) }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        window?.makeFirstResponder(self)
        beginAdjustment(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseDragged(with event: NSEvent) { continueAdjustment(at: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        guard pointerAdjustment != nil else { return }
        continueAdjustment(at: convert(event.locationInWindow, from: nil))
        endAdjustment()
    }
    override func cancelOperation(_ sender: Any?) {
        if pointerAdjustment != nil { cancelAdjustment() }
        else if let onDismiss { onDismiss() }
        else { super.cancelOperation(sender) }
    }
    override func resignFirstResponder() -> Bool { cancelAdjustment(); needsDisplay = true; return super.resignFirstResponder() }
    override func becomeFirstResponder() -> Bool { defer { needsDisplay = true }; return super.becomeFirstResponder() }
    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { super.keyDown(with: event); return }
        let step: Double = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 53: cancelOperation(nil)
        case 36, 49: onCommit?(doubleValue)
        case 123, 125: applyDiscreteValue(doubleValue - step)
        case 124, 126: applyDiscreteValue(doubleValue + step)
        case 115: applyDiscreteValue(0)
        case 119: applyDiscreteValue(180)
        case 116: applyDiscreteValue(Self.majorAngles.first { $0 > doubleValue } ?? 180)
        case 121: applyDiscreteValue(Self.majorAngles.last { $0 < doubleValue } ?? 0)
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityOrientation() -> NSAccessibilityOrientation { .horizontal }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityValue() -> Any? { NSNumber(value: doubleValue) }
    override func accessibilityMinValue() -> Any? { NSNumber(value: 0) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: 180) }
    override func accessibilityValueDescription() -> String? {
        "\(Int(doubleValue))도\([0.0: " · 접힘", 90.0: " · 직각", 180.0: " · 펼침"][doubleValue] ?? "")"
    }
    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        guard let n = accessibilityValue as? NSNumber, n.doubleValue.isFinite else { return }
        if Self.normalizedAngle(n.doubleValue) == doubleValue { if isEnabled { onCommit?(doubleValue) } }
        else { applyDiscreteValue(n.doubleValue) }
    }
    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; onCommit?(doubleValue); return true }
    override func accessibilityPerformIncrement() -> Bool {
        guard isEnabled else { return false }; applyDiscreteValue(doubleValue + 1); return true
    }
    override func accessibilityPerformDecrement() -> Bool {
        guard isEnabled else { return false }; applyDiscreteValue(doubleValue - 1); return true
    }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 9, yRadius: 9).fill() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let fg = isEnabled ? NSColor.labelColor : .disabledControlTextColor
        let sec = isEnabled ? NSColor.secondaryLabelColor : .disabledControlTextColor
        let accent = isEnabled ? NSColor.controlAccentColor : .disabledControlTextColor, center = point(for: doubleValue)
        func bar(_ w: CGFloat, _ color: NSColor) {
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: trackStartX, y: trackY - 2, width: max(0, w), height: 4), xRadius: 2, yRadius: 2).fill()
        }
        bar(trackEndX - trackStartX, .separatorColor)
        bar(center.x - trackStartX, accent)
        let p = NSMutableParagraphStyle(); p.alignment = .center
        for (i, angle) in Self.majorAngles.enumerated() {
            let sel = doubleValue == angle, r = tickHitRect(for: angle), x = point(for: angle).x, tick = NSBezierPath()
            tick.move(to: NSPoint(x: x, y: bounds.minY + 36)); tick.line(to: NSPoint(x: x, y: bounds.minY + 43))
            tick.lineWidth = sel ? 2 : 1; (sel ? accent : sec).setStroke(); tick.stroke()
            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: sel ? .bold : .medium),
                .foregroundColor: sel ? accent : fg, .paragraphStyle: p,
            ]
            if sel { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            ("\(Int(angle))°" as NSString).draw(in: NSRect(x: r.minX, y: r.minY + 5, width: r.width, height: 20), withAttributes: attrs)
            (["접기", "직각", "펼치기"][i] as NSString).draw(
                in: NSRect(x: r.minX, y: r.minY + 27, width: r.width, height: 16),
                withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: sec, .paragraphStyle: p]
            )
        }
        let knob = NSBezierPath(ovalIn: NSRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20))
        NSColor.controlBackgroundColor.setFill(); knob.fill()
        (pointerAdjustment != nil ? accent : fg).setStroke()
        knob.lineWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1; knob.stroke()
        if window?.firstResponder === self {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let f = NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 9, yRadius: 9)
            f.lineWidth = 2; f.stroke()
        }
    }
}
