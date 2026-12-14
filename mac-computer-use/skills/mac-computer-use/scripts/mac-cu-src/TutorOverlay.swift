// mac-tutor HUD: the click-through UI Focusing Spotlight and the floating, non-activating Tutor Pane.
// Presentation only: no AX reads, no input synthesis. TutorRuntime owns state and calls render(...).
import AppKit
import QuartzCore

extension TutorRGB {
    func color(alpha: CGFloat = 1) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: alpha) }
    func cg(alpha: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: alpha) }
}
private func isDark(_ appearance: NSAppearance) -> Bool { appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
private final class FlippedClipView: NSClipView { override var isFlipped: Bool { true } }
private final class FlippedDocumentView: NSView { override var isFlipped: Bool { true } }

// MARK: - Spotlight

/// Everything the spotlight draws. Rects are AppKit global coordinates.
struct TutorSpotlightModel: Equatable {
    var windowFrame: CGRect
    var screenFrame: CGRect
    /// The control to cut out; nil highlights the whole window (window_only).
    var target: CGRect?
    /// Set when the target lies outside the window: dims the window and points at that edge instead.
    var offscreenEdge: TutorEdge?
    var tone: TutorTone
    var callout: String
    var reduceMotion: Bool
}

private final class TutorPillView: NSView {
    let label = makeLabel(size: 11, weight: .semibold)
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.cornerRadius = 9; layer?.borderWidth = 1.5
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold); label.lineBreakMode = .byTruncatingTail
        addSubview(label)
    }
    required init?(coder: NSCoder) { nil }
    func set(_ text: String, tone: TutorTone, dark: Bool) -> CGSize {
        label.stringValue = text; label.textColor = TutorPalette.text(tone, dark: dark).color()
        layer?.backgroundColor = TutorPalette.chipBackground(dark: dark).cg(alpha: 0.97)
        layer?.borderColor = TutorPalette.ring(tone, dark: dark).cg()
        let size = label.fittingSize
        return CGSize(width: min(ceil(size.width) + 20, 300), height: 22)
    }
    override func layout() {
        super.layout()
        // A hidden pill keeps a zero frame; insetting it would give CGRect.null (infinite) to the label.
        let h = label.fittingSize.height
        label.frame = CGRect(x: 10, y: max(0, (bounds.height - h) / 2), width: max(0, bounds.width - 20), height: min(h, bounds.height))
    }
}

final class TutorSpotlightWindow: NSPanel {
    private let scrim = CAShapeLayer(), ringGroup = CALayer(), keyline = CAShapeLayer(), ring = CAShapeLayer(), brackets = CAShapeLayer()
    private let calloutView = TutorPillView(), edgeView = TutorPillView()
    private(set) var model: TutorSpotlightModel?
    private(set) var cutout: TutorCutout?
    private(set) var calloutPlacement: TutorCalloutPlacement?
    /// Test hooks: the live animation and bracket state.
    var isPulsing: Bool { ring.animation(forKey: "breathe") != nil }
    var bracketsVisible: Bool { !brackets.isHidden && brackets.path != nil }
    var calloutText: String { calloutView.isHidden ? "" : calloutView.label.stringValue }
    var edgeIndicatorText: String { edgeView.isHidden ? "" : edgeView.label.stringValue }
    var scrimPath: CGPath? { scrim.path }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = false; ignoresMouseEvents = true
        level = .floating; hidesOnDeactivate = false; isReleasedWhenClosed = false; animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        setAccessibilityElement(false)
        let root = NSView(frame: .zero); root.wantsLayer = true; contentView = root
        scrim.fillRule = .evenOdd
        for l in [keyline, ring, brackets] { l.fillColor = nil; l.lineCap = .round; l.lineJoin = .round; ringGroup.addSublayer(l) }
        keyline.lineWidth = 1.5; ring.lineWidth = 2.5; brackets.lineWidth = 2.5
        ring.shadowRadius = 10; ring.shadowOpacity = 0.9; ring.shadowOffset = .zero
        root.layer?.addSublayer(scrim); root.layer?.addSublayer(ringGroup)
        root.addSubview(calloutView); root.addSubview(edgeView)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func render(_ m: TutorSpotlightModel) {
        let changedTarget = model?.target != m.target || model?.tone != m.tone
        model = m
        let dark = isDark(appearance ?? NSApp.effectiveAppearance)
        let panelFrame = TutorLayout.spotlightFrame(windowFrame: m.windowFrame, screenFrame: m.screenFrame)
        if frame != panelFrame { setFrame(panelFrame, display: false) }
        let local = { (r: CGRect) in r.offsetBy(dx: -panelFrame.minX, dy: -panelFrame.minY) }
        let win = local(m.windowFrame), tone = m.tone
        CATransaction.begin(); CATransaction.setDisableActions(true)
        scrim.frame = CGRect(origin: .zero, size: panelFrame.size); ringGroup.frame = scrim.frame
        let ringColor = TutorPalette.ring(tone, dark: dark)
        ring.strokeColor = ringColor.cg(); ring.shadowColor = ringColor.cg(); brackets.strokeColor = ringColor.cg()
        keyline.strokeColor = CGColor(gray: 1, alpha: 0.95)
        let scrimPath = CGMutablePath(); scrimPath.addRoundedRect(in: win, cornerWidth: 12, cornerHeight: 12)
        var hole: CGRect?
        if let target = m.target, m.offscreenEdge == nil {
            let c = TutorLayout.spotlightCutout(targetFrame: target, windowFrame: m.windowFrame); cutout = c
            if !c.rect.isNull { hole = local(c.rect) }
        } else { cutout = nil }
        if let hole {
            let r = min(TutorLayout.cutoutRadius, hole.width / 2, hole.height / 2)
            scrimPath.addRoundedRect(in: hole, cornerWidth: r, cornerHeight: r)
            scrim.fillColor = CGColor(gray: 0, alpha: TutorPalette.scrimAlpha(dark: dark))
            keyline.path = CGPath(roundedRect: hole, cornerWidth: r, cornerHeight: r, transform: nil)
            let outer = hole.insetBy(dx: -2, dy: -2)
            ring.path = CGPath(roundedRect: outer, cornerWidth: r + 2, cornerHeight: r + 2, transform: nil)
            brackets.path = Self.cornerBrackets(around: outer.insetBy(dx: -3, dy: -3), length: 8)
        } else if m.target == nil, m.offscreenEdge == nil {
            // window_only: outline the whole window without dimming it.
            scrim.fillColor = CGColor(gray: 0, alpha: 0)
            let r = win.insetBy(dx: -2, dy: -2)
            keyline.path = CGPath(roundedRect: win, cornerWidth: 12, cornerHeight: 12, transform: nil)
            ring.path = CGPath(roundedRect: r, cornerWidth: 14, cornerHeight: 14, transform: nil)
            brackets.path = Self.cornerBrackets(around: r.insetBy(dx: -3, dy: -3), length: 8)
        } else {
            scrim.fillColor = CGColor(gray: 0, alpha: TutorPalette.scrimAlpha(dark: dark) * 0.6)
            keyline.path = nil; ring.path = nil; brackets.path = nil
        }
        scrim.path = scrimPath
        brackets.isHidden = !m.reduceMotion
        CATransaction.commit()

        // Callout pill beside the cutout (or inside the top of the window for window_only).
        calloutView.isHidden = m.offscreenEdge != nil
        if !calloutView.isHidden {
            let size = calloutView.set(m.callout, tone: tone, dark: dark)
            let anchor = cutout.flatMap { $0.rect.isNull ? nil : $0.rect }
            let placed: TutorCalloutPlacement
            if let anchor {
                placed = TutorLayout.placeCallout(targetFrame: anchor.insetBy(dx: TutorLayout.cutoutOutset, dy: TutorLayout.cutoutOutset),
                                                  windowFrame: m.windowFrame, calloutSize: size)
            } else {
                placed = TutorCalloutPlacement(frame: TutorLayout.edgeIndicator(edge: .top, windowFrame: m.windowFrame, size: size), side: .top, fits: true)
            }
            calloutPlacement = placed; calloutView.frame = local(placed.frame); calloutView.needsLayout = true
        } else { calloutPlacement = nil }
        edgeView.isHidden = m.offscreenEdge == nil
        if let edge = m.offscreenEdge {
            let arrow = ["top": "↑ 위쪽", "bottom": "↓ 아래쪽", "left": "← 왼쪽", "right": "→ 오른쪽"][edge.rawValue]!
            let size = edgeView.set("⚠ \(arrow)에 있음 · 스크롤해서 찾기", tone: .warning, dark: dark)
            edgeView.frame = local(TutorLayout.edgeIndicator(edge: edge, windowFrame: m.windowFrame, size: size)); edgeView.needsLayout = true
        }
        updateMotion(settle: changedTarget)
    }

    /// Breathing ring, or static corner brackets under Reduce Motion.
    private func updateMotion(settle: Bool) {
        guard let m = model, ring.path != nil, !m.reduceMotion else { ring.removeAllAnimations(); ringGroup.removeAllAnimations(); return }
        if ring.animation(forKey: "breathe") == nil {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.65; breathe.toValue = 1.0; breathe.duration = 1.4; breathe.autoreverses = true
            breathe.repeatCount = .infinity; breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            ring.add(breathe, forKey: "breathe")
        }
        if settle { pulse() }
    }

    /// One 260 ms ease-out settle of the ring (step change, 다시 확인, target chip). No-op under Reduce Motion.
    func pulse() {
        guard let m = model, !m.reduceMotion, ring.path != nil else { return }
        let settle = CABasicAnimation(keyPath: "lineWidth")
        settle.fromValue = 7; settle.toValue = 2.5; settle.duration = 0.26; settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(settle, forKey: "settle")
    }

    static func cornerBrackets(around r: CGRect, length l: CGFloat) -> CGPath {
        let p = CGMutablePath()
        for (corner, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), l, l), (CGPoint(x: r.maxX, y: r.minY), -l, l),
                                 (CGPoint(x: r.minX, y: r.maxY), l, -l), (CGPoint(x: r.maxX, y: r.maxY), -l, -l)] {
            p.move(to: CGPoint(x: corner.x, y: corner.y + dy)); p.addLine(to: corner); p.addLine(to: CGPoint(x: corner.x + dx, y: corner.y))
        }
        return p
    }

    func hideSpotlight() { ring.removeAllAnimations(); orderOut(nil) }
}

// MARK: - Tutor Pane

enum TutorPaneAction: Equatable {
    case prev, next, skip, recheck, close, focusTarget, bringFront, collapse(Bool), checklist(Bool), moved(CGPoint)
}

final class TutorPaneWindow: NSPanel {
    var onAction: ((TutorPaneAction) -> Void)?
    private(set) var content: TutorPaneContent?
    private(set) var isCollapsed = false, isChecklistExpanded = false

    private let glass = NSVisualEffectView(), stack = NSStackView()
    private let icon = NSImageView(), appLabel = makeLabel(size: 12, weight: .semibold), stepPill = makeLabel(size: 11, weight: .semibold)
    private let pillBox = NSView(), statusBox = NSView(), statusLabel = makeLabel(size: 12, weight: .semibold)
    private let titleLabel = makeLabel(size: 15, weight: .semibold, wrap: true)
    private let detailLabel = makeLabel(size: 12.5, color: .secondaryLabelColor, wrap: true)
    private let detailDocument = FlippedDocumentView(), detailScroll = NSScrollView()
    private var detailHeightConstraint: NSLayoutConstraint?
    private var lastDetailKey: (Int, String)?
    private let checklist = NSStackView(), checklistScroll = NSScrollView()
    private var checklistHeightConstraint: NSLayoutConstraint?
    private(set) var collapseButton: FirstMouseButton!, closeButton: FirstMouseButton!, frontButton: FirstMouseButton!
    private(set) var chipButton: FirstMouseButton!, checklistButton: FirstMouseButton!
    private(set) var prevButton: FirstMouseButton!, recheckButton: FirstMouseButton!, skipButton: FirstMouseButton!, primaryButton: FirstMouseButton!
    private let footer = NSStackView()
    private var placing = false

    var allButtons: [FirstMouseButton] {
        [collapseButton, closeButton, frontButton, chipButton, checklistButton, prevButton, recheckButton, skipButton, primaryButton]
    }
    var statusText: String { statusLabel.stringValue }
    var checklistRowTexts: [String] { checklist.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue } }
    var titleTextField: NSTextField { titleLabel }
    var detailTextField: NSTextField { detailLabel }
    var detailScrollView: NSScrollView { detailScroll }
    var footerView: NSStackView { footer }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: TutorLayout.paneWidth, height: TutorLayout.minPaneHeight),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = true; isMovableByWindowBackground = true
        // isFloatingPanel resets level to .floating, so the pane's own level is set after it.
        isFloatingPanel = true; hidesOnDeactivate = false; becomesKeyOnlyIfNeeded = true; isReleasedWhenClosed = false
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        animationBehavior = .none; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        title = "mac-cu 튜터"; setAccessibilityLabel("mac-cu 튜터")
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSWindow.didMoveNotification, object: self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private func button(_ title: String, ax: String, tip: String? = nil, _ action: Selector) -> FirstMouseButton {
        let b = FirstMouseButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded; b.controlSize = .regular; b.font = .systemFont(ofSize: 12)
        b.setAccessibilityLabel(ax); b.toolTip = tip ?? ax
        return b
    }

    private func build() {
        glass.material = .hudWindow; glass.blendingMode = .behindWindow; glass.state = .active
        glass.wantsLayer = true; glass.layer?.cornerRadius = 16; glass.layer?.masksToBounds = true; glass.layer?.borderWidth = 0.5
        contentView = glass

        icon.imageScaling = .scaleProportionallyUpOrDown; icon.setAccessibilityLabel("대상 앱 아이콘")
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true; icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        appLabel.lineBreakMode = .byTruncatingTail; appLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stepPill.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold); stepPill.setAccessibilityLabel("단계")
        pillBox.wantsLayer = true; pillBox.layer?.cornerRadius = 8; pillBox.translatesAutoresizingMaskIntoConstraints = false
        stepPill.translatesAutoresizingMaskIntoConstraints = false; pillBox.addSubview(stepPill)
        NSLayoutConstraint.activate([stepPill.leadingAnchor.constraint(equalTo: pillBox.leadingAnchor, constant: 7),
                                     stepPill.trailingAnchor.constraint(equalTo: pillBox.trailingAnchor, constant: -7),
                                     stepPill.centerYAnchor.constraint(equalTo: pillBox.centerYAnchor),
                                     pillBox.heightAnchor.constraint(equalToConstant: 20)])
        collapseButton = button("", ax: "튜터 창 접기", tip: "접기", #selector(tapCollapse))
        closeButton = button("", ax: "튜터 닫기", tip: "닫기 (Esc)", #selector(tapClose))
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        collapseButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "튜터 창 접기")?.withSymbolConfiguration(symbolConfig)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "튜터 닫기")?.withSymbolConfiguration(symbolConfig)
        for b in [collapseButton!, closeButton!] {
            b.isBordered = false; b.imagePosition = .imageOnly; b.contentTintColor = .secondaryLabelColor
            b.widthAnchor.constraint(equalToConstant: 22).isActive = true; b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        }
        let top = NSStackView(views: [icon, appLabel, pillBox, collapseButton, closeButton])
        top.orientation = .horizontal; top.spacing = 8; top.alignment = .centerY
        top.heightAnchor.constraint(equalToConstant: 28).isActive = true

        statusBox.wantsLayer = true; statusBox.layer?.cornerRadius = 8
        statusLabel.lineBreakMode = .byTruncatingTail; statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        recheckButton = button("다시 확인", ax: "현재 단계 다시 확인", tip: "다시 확인 (⌘R)", #selector(tapRecheck)); recheckButton.controlSize = .small
        frontButton = button("창 앞으로", ax: "대상 창 앞으로 가져오기", #selector(tapFront)); frontButton.controlSize = .small
        let statusRow = NSStackView(views: [statusLabel, NSView(), recheckButton, frontButton])
        statusRow.orientation = .horizontal; statusRow.spacing = 6; statusRow.alignment = .centerY; statusRow.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 6)
        statusRow.translatesAutoresizingMaskIntoConstraints = false; statusBox.addSubview(statusRow)
        NSLayoutConstraint.activate([statusRow.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor), statusRow.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor),
                                     statusRow.topAnchor.constraint(equalTo: statusBox.topAnchor), statusRow.bottomAnchor.constraint(equalTo: statusBox.bottomAnchor),
                                     statusBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 28)])
        statusLabel.setAccessibilityRole(.staticText)

        for l in [titleLabel, detailLabel] {
            l.maximumNumberOfLines = 0
            l.lineBreakMode = .byWordWrapping
            l.usesSingleLineMode = false
            l.cell?.wraps = true
            l.cell?.isScrollable = false
        }
        titleLabel.preferredMaxLayoutWidth = TutorLayout.paneWidth - 32
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.setContentHuggingPriority(.required, for: .vertical)
        titleLabel.setAccessibilityLabel("현재 단계 안내")
        detailLabel.setAccessibilityLabel("현재 단계 설명")
        detailDocument.addSubview(detailLabel)
        let detailClip = FlippedClipView(); detailClip.drawsBackground = false; detailScroll.contentView = detailClip
        detailScroll.drawsBackground = false; detailScroll.borderType = .noBorder
        detailScroll.hasVerticalScroller = false; detailScroll.autohidesScrollers = true
        detailScroll.documentView = detailDocument
        detailHeightConstraint = detailScroll.heightAnchor.constraint(equalToConstant: 0)
        detailHeightConstraint?.isActive = true

        chipButton = button("◎", ax: "대상 컨트롤", #selector(tapChip))
        chipButton.isBordered = false; chipButton.wantsLayer = true; chipButton.layer?.cornerRadius = 8; chipButton.alignment = .left
        chipButton.heightAnchor.constraint(equalToConstant: 26).isActive = true
        checklistButton = button("단계 목록 ▸", ax: "단계 목록 펼치기", #selector(tapChecklist))
        checklistButton.isBordered = false; checklistButton.font = .systemFont(ofSize: 11.5, weight: .medium); checklistButton.contentTintColor = .secondaryLabelColor
        checklist.orientation = .vertical; checklist.alignment = .leading; checklist.spacing = 3
        let clip = FlippedClipView(); clip.drawsBackground = false; checklistScroll.contentView = clip
        checklistScroll.drawsBackground = false; checklistScroll.borderType = .noBorder
        checklistScroll.hasVerticalScroller = true; checklistScroll.autohidesScrollers = true
        checklistScroll.documentView = checklist; checklistScroll.isHidden = true
        checklistHeightConstraint = checklistScroll.heightAnchor.constraint(equalToConstant: 0)
        checklistHeightConstraint?.isActive = true

        prevButton = button("이전", ax: "이전 단계로 돌아가기", tip: "이전 (⌘←)", #selector(tapPrev))
        skipButton = button("건너뛰기", ax: "이 단계 건너뛰기", #selector(tapSkip))
        primaryButton = button("다음", ax: "다음 단계로", tip: "다음 (⌘→)", #selector(tapNext))
        footer.setViews([prevButton, skipButton, NSView(), primaryButton], in: .leading)
        footer.orientation = .horizontal; footer.spacing = 6; footer.alignment = .centerY

        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 12, right: 12)
        stack.setViews([top, statusBox, titleLabel, detailScroll, chipButton, checklistButton, checklistScroll, footer], in: .top)
        for v in [top, statusBox, detailScroll, chipButton!, checklistScroll, footer] { v.widthAnchor.constraint(equalToConstant: TutorLayout.paneWidth - 28).isActive = true }
        titleLabel.widthAnchor.constraint(equalToConstant: TutorLayout.paneWidth - 32).isActive = true
        stack.translatesAutoresizingMaskIntoConstraints = false; glass.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: glass.leadingAnchor), stack.topAnchor.constraint(equalTo: glass.topAnchor),
                                     stack.widthAnchor.constraint(equalToConstant: TutorLayout.paneWidth)])
    }

    /// Updates every view from pane content and returns the size the pane needs.
    @discardableResult func render(_ c: TutorPaneContent, appIcon: NSImage?) -> CGSize {
        content = c
        let dark = isDark(appearance ?? NSApp.effectiveAppearance)
        glass.layer?.borderColor = dark ? CGColor(gray: 1, alpha: 0.16) : CGColor(gray: 0, alpha: 0.10)
        let chipFill = dark ? CGColor(gray: 1, alpha: 0.09) : CGColor(gray: 0, alpha: 0.055)
        pillBox.layer?.backgroundColor = chipFill; chipButton.layer?.backgroundColor = chipFill
        icon.image = appIcon ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        appLabel.stringValue = isCollapsed ? c.title : [c.appName, c.windowName].compactMap { $0 }.joined(separator: " · ")
        appLabel.setAccessibilityLabel(isCollapsed ? "현재 단계: \(c.title)" : "대상: \(appLabel.stringValue)")
        stepPill.stringValue = c.stepPill; pillBox.setAccessibilityLabel("단계 \(c.stepIndex) / \(c.totalSteps)")
        statusLabel.stringValue = c.statusText; statusLabel.textColor = TutorPalette.text(c.tone, dark: dark).color()
        statusLabel.setAccessibilityLabel("상태: \(c.statusText)")
        statusBox.layer?.backgroundColor = TutorPalette.chipBackground(dark: dark).cg()
        statusBox.layer?.borderColor = TutorPalette.ring(c.tone, dark: dark).cg(alpha: 0.55); statusBox.layer?.borderWidth = 1
        titleLabel.stringValue = c.title
        titleLabel.invalidateIntrinsicContentSize()
        detailLabel.stringValue = c.detail ?? ""
        chipButton.title = c.chipText
        chipButton.toolTip = c.chipText
        chipButton.setAccessibilityLabel("대상 컨트롤 \(c.chipText.dropFirst(2)) · 누르면 대상 창을 앞으로 가져오고 위치를 다시 표시합니다")
        if checklist.arrangedSubviews.count != c.rows.count || checklistRowTexts != c.rows.map({ "\($0.mark) \($0.title)" }) {
            checklist.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for row in c.rows {
                let l = makeLabel("\(row.mark) \(row.title)", size: 11.5, weight: row.current ? .semibold : .regular,
                                  color: row.current ? .labelColor : .secondaryLabelColor)
                l.lineBreakMode = .byTruncatingTail; l.toolTip = row.title
                l.widthAnchor.constraint(lessThanOrEqualToConstant: TutorLayout.paneWidth - 40).isActive = true
                checklist.addArrangedSubview(l)
            }
        }
        prevButton.isEnabled = c.canGoBack; skipButton.isEnabled = !c.finished; recheckButton.isEnabled = !c.finished
        let primary = c.finished ? "닫기" : c.primaryTitle
        primaryButton.setAccessibilityLabel(c.finished ? "튜터 닫기" : c.isLastStep ? "안내 완료" : "다음 단계로")
        primaryButton.toolTip = c.finished ? "닫기" : "\(primary) (⌘→)"
        if c.verified && !c.finished {
            primaryButton.bezelColor = TutorPalette.verifiedFill.color()
            primaryButton.attributedTitle = NSAttributedString(string: primary, attributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 12, weight: .semibold)])
        } else {
            primaryButton.bezelColor = nil; primaryButton.title = primary
        }
        primaryButton.keyEquivalent = ""
        applyCollapse()
        return frame.size
    }

    private func applyCollapse() {
        let c = content
        let showDetail = !isCollapsed && c?.detail != nil
        let showChecklist = !isCollapsed && isChecklistExpanded
        statusBox.isHidden = isCollapsed; titleLabel.isHidden = isCollapsed; checklistButton.isHidden = isCollapsed; footer.isHidden = isCollapsed
        detailScroll.isHidden = !showDetail
        chipButton.isHidden = isCollapsed || c?.finished != false
        checklistScroll.isHidden = !showChecklist
        let finished = c?.finished == true
        let recover = c?.showRecover == true
        frontButton.isHidden = !recover
        recheckButton.isHidden = finished || recover
        prevButton.isHidden = finished
        skipButton.isHidden = finished
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        collapseButton.image = NSImage(systemSymbolName: isCollapsed ? "chevron.right" : "chevron.down",
                                       accessibilityDescription: isCollapsed ? "튜터 창 펼치기" : "튜터 창 접기")?.withSymbolConfiguration(symbolConfig)
        collapseButton.setAccessibilityLabel(isCollapsed ? "튜터 창 펼치기" : "튜터 창 접기")
        collapseButton.toolTip = isCollapsed ? "펼치기" : "접기"
        checklistButton.title = isChecklistExpanded ? "단계 목록 ▾" : "단계 목록 ▸"
        checklistButton.setAccessibilityLabel(isChecklistExpanded ? "단계 목록 접기" : "단계 목록 펼치기")

        // Measure non-scrollable chrome (including wrapped title and visible stack gaps) so detail and checklist share
        // the remaining height budget without ever clipping the footer outside maxExpandedPaneHeight.
        detailHeightConstraint?.constant = 0
        checklistHeightConstraint?.constant = 0
        stack.layoutSubtreeIfNeeded()
        let chromeHeight = ceil(stack.fittingSize.height)
        let remaining = max(0, TutorLayout.maxExpandedPaneHeight - chromeHeight)

        var checklistNeeded: CGFloat = 0
        if showChecklist {
            checklist.layoutSubtreeIfNeeded()
            checklistNeeded = ceil(checklist.fittingSize.height)
        }
        let measureDetail: (CGFloat) -> CGFloat = { width in
            ceil(self.detailLabel.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height) + 2
        }
        var detailWidth = TutorLayout.paneWidth - 32
        var detailNeeded: CGFloat = showDetail ? measureDetail(detailWidth) : 0
        let checklistCap = min(checklistNeeded, TutorLayout.checklistMaxHeight)
        let detailHeight: CGFloat, checklistHeight: CGFloat
        if showDetail && showChecklist {
            if detailNeeded + checklistCap <= remaining {
                detailHeight = detailNeeded; checklistHeight = checklistCap
            } else {
                let minDetail = min(detailNeeded, 110)
                checklistHeight = min(checklistCap, max(min(checklistCap, 60), remaining - minDetail))
                detailHeight = min(detailNeeded, max(44, remaining - checklistHeight))
            }
        } else if showDetail {
            detailHeight = min(detailNeeded, max(44, remaining))
            checklistHeight = 0
        } else if showChecklist {
            detailHeight = 0
            checklistHeight = min(checklistCap, max(44, remaining))
        } else {
            detailHeight = 0; checklistHeight = 0
        }

        if showDetail {
            var needsScroll = detailNeeded > detailHeight + 0.5
            if needsScroll && detailScroll.scrollerStyle == .legacy {
                detailWidth = TutorLayout.paneWidth - 48
                detailNeeded = measureDetail(detailWidth)
                needsScroll = detailNeeded > detailHeight + 0.5
            }
            let wasScrollable = detailScroll.hasVerticalScroller
            detailScroll.hasVerticalScroller = needsScroll
            detailDocument.frame = CGRect(x: 0, y: 0, width: detailWidth, height: max(detailNeeded, detailHeight))
            detailLabel.frame = CGRect(x: 0, y: 0, width: detailWidth, height: detailNeeded)
            detailHeightConstraint?.constant = detailHeight
            let key = c.map { ($0.stepIndex, $0.detail ?? "") }
            let changed = key?.0 != lastDetailKey?.0 || key?.1 != lastDetailKey?.1
            lastDetailKey = key
            if changed {
                detailScroll.contentView.setBoundsOrigin(.zero)
                detailScroll.reflectScrolledClipView(detailScroll.contentView)
            }
            if needsScroll && (changed || !wasScrollable) { detailScroll.flashScrollers() }
        } else {
            detailScroll.hasVerticalScroller = false
            detailHeightConstraint?.constant = 0
            if c?.detail == nil { lastDetailKey = nil }
        }
        if showChecklist {
            checklist.frame = CGRect(x: 0, y: 0, width: TutorLayout.paneWidth - 28, height: checklistNeeded)
            checklistHeightConstraint?.constant = checklistHeight
        } else {
            checklistHeightConstraint?.constant = 0
        }

        stack.layoutSubtreeIfNeeded()
        let rawHeight = max(TutorLayout.minPaneHeight, ceil(stack.fittingSize.height))
        let height = isCollapsed ? TutorLayout.collapsedHeight : min(rawHeight, TutorLayout.maxExpandedPaneHeight)
        if abs(frame.height - height) > 0.5 {
            let top = frame.maxY
            place(CGRect(x: frame.minX, y: top - height, width: TutorLayout.paneWidth, height: height))
        }
        glass.layoutSubtreeIfNeeded()
    }

    /// Programmatic placement; only user drags are reported as `.moved`.
    func place(_ rect: CGRect) {
        placing = true; setFrame(rect, display: true); placing = false
    }
    @objc private func moved(_ n: Notification) { if !placing { onAction?(.moved(frame.origin)) } }

    func setCollapsed(_ collapsed: Bool) { isCollapsed = collapsed; if let c = content { render(c, appIcon: icon.image) } }
    func setChecklistExpanded(_ expanded: Bool) { isChecklistExpanded = expanded; if let c = content { render(c, appIcon: icon.image) } }

    @objc private func tapCollapse() { setCollapsed(!isCollapsed); onAction?(.collapse(isCollapsed)) }
    @objc private func tapClose() { onAction?(.close) }
    @objc private func tapFront() { onAction?(.bringFront) }
    @objc private func tapChip() { onAction?(.focusTarget) }
    @objc private func tapChecklist() { setChecklistExpanded(!isChecklistExpanded); onAction?(.checklist(isChecklistExpanded)) }
    @objc private func tapPrev() { onAction?(.prev) }
    @objc private func tapRecheck() { onAction?(.recheck) }
    @objc private func tapSkip() { onAction?(.skip) }
    @objc private func tapNext() { onAction?(content?.finished == true ? .close : .next) }

    /// ⌘← 이전, ⌘→ 다음/완료, ⌘R 다시 확인 while the pane is key.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.keyCode {
        case 123: if prevButton.isEnabled { tapPrev() }; return true
        case 124: tapNext(); return true
        case 15: if recheckButton.isEnabled { tapRecheck() }; return true
        default: return super.performKeyEquivalent(with: event)
        }
    }
    override func cancelOperation(_ sender: Any?) { tapClose() }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { tapClose() } else { super.keyDown(with: event) } }
}
