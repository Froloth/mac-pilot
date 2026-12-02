import AppKit
import SwiftUI

struct SimulatorToolboxMotion {
    let delay, duration, bounce: Double
    init(row: Int, column: Int) {
        delay = Double((row * 2 + column) % 7) * 0.01
        duration = 0.44 + Double((row + column * 2) % 5) * 0.02
        bounce = 0.04 + Double((row + column) % 3) * 0.02
    }
}

func simulatorToolboxFrame(row: Int, column: Int, columns: Int, span: Int, in size: CGSize, lcd: CGRect, expanded: Bool) -> CGRect {
    let heights: [CGFloat] = [44, 60, 44, 44, 44, 44, 64, 44]
    let scale = min(1, max(0, size.height) / simulatorToolboxHeight)
    let gap = 24 * scale, width = max(1, size.width - simulatorToolboxGap)
    let cell = max(1, (width - gap * CGFloat(columns - 1)) / CGFloat(columns))
    let top = heights.prefix(row).reduce(6, +) + CGFloat(row) * 24, x = CGFloat(column) * (cell + gap)
    let frame = CGRect(x: x, y: size.height - (top + heights[row]) * scale,
                       width: min(width - x, cell * CGFloat(span) + gap * CGFloat(span - 1)), height: heights[row] * scale)
    if expanded { return frame.offsetBy(dx: simulatorToolboxGap, dy: 0) }
    let closedH = min(size.height * 0.82, max(1, lcd.height)), vScale = closedH / max(1, size.height)
    return CGRect(x: min(0, lcd.maxX) - 2 * simulatorToolboxRim - width * 0.82 + frame.minX * 0.82,
                  y: lcd.midY - closedH / 2 + frame.minY * vScale, width: frame.width * 0.82, height: frame.height * vScale)
}

struct SimulatorToolActivity {
    let id = UUID(), started = Date(), connection: UUID?, request: String?
    let action, control, source, summary: String
    let inspectionRead, mutatesDevice: Bool
    var title: String {
        ["button.home": "홈", "button.lock": "잠금", "button.side": "측면 버튼", "button.siri": "Siri", "rotate": "회전",
         "hinge": "접기", "crown": "Crown", "type": "글자 입력", "paste": "붙여넣기", "key": "키 전송", "gesture": "제스처",
         "describe": "화면 요소", "wait": "요소 대기", "tap": "탭", "press": "접근성 실행", "views": "UIView 검사",
         "screenshot": "캡처", "window": "LCD 창"][control] ?? action
    }
    init(arguments: [String: Any], source: String, connection: UUID? = nil, request: String? = nil) {
        self.connection = connection; self.request = request; self.source = source
        let action = arguments["action"] as? String ?? ""; self.action = action
        inspectionRead = action == "axSnapshot" || (action == "describe" && arguments["inspection"] as? Bool == true)
        mutatesDevice = ["rotate", "button", "gesture", "tap", "swipe", "press", "key", "type", "paste", "crown"].contains(action) ||
            (action == "hinge" && (arguments["degrees"] != nil || arguments["state"] != nil))
        control = (arguments["button"] as? String).map { "\(action).\($0)" } ?? action
        if let sel = arguments["inspectionElement"] as? [String: Any] {
            summary = "선택: " + (["label", "value", "identifier"].compactMap { sel[$0] as? String }.first { !$0.isEmpty } ?? "이름 없는 요소")
            return
        }
        let skip: Set<String> = ["device", "action", "inspection", "inspectionPid", "inspectionElement", "inspectionScope"]
        summary = arguments.keys.sorted().filter { !skip.contains($0) }.map { key in
            key == "ax" ? "capture/node bound AX operation"
            : key == "text" ? "글자 \((arguments[key] as? String ?? "").count)자"
            : key == "frames" ? "접점 프레임 \((arguments[key] as? [Any] ?? []).count)개"
            : "\(key)=\(String(describing: arguments[key]!).prefix(80))"
        }.joined(separator: " · ")
    }
}

func simulatorToolboxContacts(from: CGPoint, to: CGPoint?, fingers: Int, seconds: Double, screen: CGSize) throws -> [[String: Any]] {
    func err(_ code: Int, _ msg: String) -> NSError { NSError(domain: "SimulatorToolbox", code: code, userInfo: [NSLocalizedDescriptionKey: msg]) }
    guard (1...3).contains(fingers), seconds.isFinite, seconds >= 0.02, seconds <= 10 else {
        throw err(1, "손가락은 1~3개, 시간은 0.02~10초로 입력하세요.")
    }
    func touches(_ at: CGPoint, _ phase: String) throws -> [[String: Any]] {
        try (0..<fingers).map { i in
            let x = at.x + CGFloat(i) * 24
            guard x.isFinite, at.y.isFinite, x >= 0, x < screen.width, at.y >= 0, at.y < screen.height else {
                throw err(2, "모든 접점이 LCD 화면 안에 있어야 합니다. 손가락 사이 간격은 24pt입니다.")
            }
            return ["id": i + 1, "phase": phase, "x": x, "y": at.y]
        }
    }
    var frames: [[String: Any]] = [["time": 0.0, "touches": try touches(from, "down")]]
    if let to { frames.append(["time": seconds * 0.9, "touches": try touches(to, "move")]) }
    frames.append(["time": seconds, "touches": try touches(to ?? from, "up")])
    return frames
}

func simulatorToolboxViewRequest(_ input: String) -> [String: Any] {
    let parts = input.split(separator: ">", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    return parts.count == 2 ? ["action": "views", "app": parts[0], "query": parts[1]] : ["action": "views", "query": input]
}

private func toolboxResponseText(_ r: [String: Any]) -> String? {
    (r["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
}
private func toolboxVStack(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
    let s = NSStackView(views: views); s.orientation = .vertical; s.alignment = .leading; s.spacing = spacing; return s
}
private func toolboxScroll(_ doc: NSView, frame: CGRect = .zero, height: CGFloat? = nil, inset: CGFloat? = nil) -> NSScrollView {
    let sv = NSScrollView(frame: frame); sv.hasVerticalScroller = true; sv.documentView = doc
    if let height { sv.heightAnchor.constraint(equalToConstant: height).isActive = true }
    if let inset {
        doc.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([doc.widthAnchor.constraint(equalTo: sv.contentView.widthAnchor, constant: -2 * inset),
                                     doc.leadingAnchor.constraint(equalTo: sv.contentView.leadingAnchor, constant: inset),
                                     doc.topAnchor.constraint(equalTo: sv.contentView.topAnchor, constant: inset)])
    }
    return sv
}
private func configureReadOnlyTextView(_ v: NSTextView, font: NSFont, label: String, text: String) {
    v.isEditable = false; v.isSelectable = true; v.font = font; v.isVerticallyResizable = true
    v.isHorizontallyResizable = false; v.textContainer?.widthTracksTextView = true
    v.setAccessibilityLabel(label); v.string = text
}

final class SimulatorToolboxView: NSView {
    private static let hiddenInInspection: Set<String> = ["button.home", "button.lock", "button.siri", "rotate", "hinge", "type", "paste", "key", "crown"]
    private static func stdButton(_ title: String) -> NSButton { NSButton(title: title, target: nil, action: nil) }
    private struct Component {
        let glass: SimulatorGlassView, control: NSControl, name: String, row: Int, column: Int, columns: Int, span: Int
        let build: (() throws -> [String: Any])?
    }

    var onRun: ([String: Any]) -> Void = { _ in }, onPresentReport: ((NSPopover, NSView, NSView) -> Void)?
    var onShowPersistentResult: () -> Void = {}, onOpen3D: () -> Void = {}, onCloseInspection: () -> Void = {}
    var onAvailabilityChanged: (Bool) -> Void = { _ in }, onInspectionPickMode: (Bool) -> Void = { _ in }
    var onInspectionSelection: (CGRect?) -> Void = { _ in }, confirmAction: (String) -> Bool = SimulatorToolboxView.confirm
    let report = NSPopover()
    private(set) var screenSize = CGSize(width: 1, height: 1), busy = false, manualPending = false
    var retractionLCD = CGRect(x: -simulatorToolboxWidth, y: 0, width: simulatorToolboxWidth, height: simulatorToolboxHeight) {
        didSet { if oldValue != retractionLCD { needsLayout = true } }
    }
    private let section = NSSegmentedControl(labels: ["화면 요소", "뷰 구조", "결과"], trackingMode: .selectOne, target: nil, action: nil)
    private let reportRoot = NSView(frame: CGRect(x: 0, y: 0, width: 380, height: 500))
    private let continueResult = stdButton("검사 도구에서 계속 보기"), retryButton = stdButton("같은 입력으로 재시도")
    private let pasteRecovery = stdButton("같은 글자 붙여넣기…"), basicInspection = stdButton("‹ 화면 요소 목록"), status = stdButton("활동 · 대기")
    private let viewHierarchy = SimulatorViewHierarchyBrowser(frame: .zero), browser = SimulatorElementBrowser(frame: .zero)
    private let angle = NSSlider(value: 180, minValue: 0, maxValue: 180, target: nil, action: nil)
    private let angleLabel = NSTextField(labelWithString: "접기 각도"), argumentsLabel = NSTextField(wrappingLabelWithString: "")
    private let recent = NSTextField(wrappingLabelWithString: ""), result = NSTextView(), images = NSStackView()
    private var reportBody: NSScrollView!, inspectionLabels: [NSControl: NSTextField] = [:], handlers: [ObjectIdentifier: () -> Void] = [:]
    private var current: UUID?, lastManual: [String: Any]?, history: [String] = [], components: [Component] = []
    private var inspectionEscapeMonitor: Any?, inspectionGeometry = "", inspectionReadGeometry: String?, inspectionScope: [String: Any]?
    private var angleGlass: SimulatorGlassView?, orientationControl: NSPopUpButton?
    private var resultsSelected = false, hierarchySelected = false, advancedInspection = false, inspectionPresentation = false
    private var expanded = false, transitioning = false, animationRequested = false, animationCompleted = false
    private var animationVersion = 0, animationTargets: [CGRect] = [], settlement: DispatchWorkItem?, transitionCompletion: (() -> Void)?
    private var acceptsInput: Bool { expanded && !transitioning && !isHiddenOrHasHiddenAncestor }
    var glassSpacing: CGFloat { 18 * min(1, max(0, bounds.height) / simulatorToolboxHeight) }
    var visibleGlassFrames: [CGRect] { components.filter { !$0.glass.isHidden }.map(\.glass.frame) }
    var clippedGlassFrames: [CGRect] { visibleGlassFrames.map { $0.intersection(bounds) }.filter { !$0.isEmpty } }
    var glassIsRetracted: Bool {
        visibleGlassFrames.allSatisfy {
            $0.maxX + simulatorToolboxRim <= min(0, retractionLCD.maxX) &&
            $0.insetBy(dx: -simulatorToolboxRim, dy: -simulatorToolboxRim).intersection(bounds).isEmpty
        }
    }

    init(deviceName: String, isWatch: Bool) {
        super.init(frame: CGRect(x: 0, y: 0, width: simulatorToolboxWidth + simulatorToolboxGap, height: simulatorToolboxHeight))
        clipsToBounds = true; setAccessibilityElement(false); setAccessibilityLabel(deviceName + " 도구")
        for (col, item) in [("홈", "home"), ("잠금", "lock"), ("Siri", "siri")].enumerated() {
            add(button(item.0), name: "button." + item.1, row: 0, column: col, columns: 3) { ["action": "button", "button": item.1] }
        }
        if isWatch {
            for (col, item) in [("Crown 위로", -60.0), ("Crown 아래로", 60.0)].enumerated() {
                add(button(item.0), name: "crown", row: 1, column: col) { ["action": "crown", "amount": item.1] }
            }
        } else {
            let orient = popup(["세로", "가로 왼쪽", "가로 오른쪽", "거꾸로"], label: "방향 · 선택 즉시 회전")
            orientationControl = orient
            add(orient, name: "rotate", row: 1, column: 0) {
                ["action": "rotate", "orientation": ["portrait", "landscape-left", "landscape-right", "upside-down"][orient.indexOfSelectedItem]]
            }
            angle.isContinuous = false; angle.setAccessibilityLabel("접기 각도 · 놓으면 적용")
            let slider = angle
            add(angle, name: "hinge", row: 1, column: 1) { ["action": "hinge", "degrees": slider.doubleValue] }
            angleGlass = components.last?.glass; angleLabel.font = .systemFont(ofSize: 11)
            angleGlass?.content.addSubview(angleLabel); angleGlass?.isHidden = true
        }
        let text = field("기기로 보낼 글자 ⏎")
        add(text, name: "type", row: 2, column: 0, columns: 3, span: 2) { ["action": "type", "text": text.stringValue] }
        add(button("붙여넣기…"), name: "paste", row: 2, column: 2, columns: 3) {
            ["action": "paste", "text": NSPasteboard.general.string(forType: .string) ?? ""]
        }
        for (row, col, name, title, key) in [
            (3, 0, "key", "키 · Return, cmd+a ⏎", "key"), (3, 1, "describe", "화면 요소 검색 ⏎", "query"),
            (4, 0, "wait", "기다릴 요소 ⏎", "target"), (4, 1, "tap", "탭할 요소 ⏎", "target"),
            (5, 0, "press", "접근성 실행 ⏎", "target"), (5, 1, "views", "UIView · 앱ID > 클래스 ⏎", "query"),
        ] {
            let input = field(title)
            add(input, name: name, row: row, column: col) {
                if name == "views" { return simulatorToolboxViewRequest(input.stringValue) }
                var p: [String: Any] = ["action": name, key: input.stringValue]; if name == "wait" { p["timeout"] = 10 }; return p
            }
        }
        for i in 0..<3 {
            let pad = SimulatorGesturePad(fingers: i + 1); pad.onError = { [weak self] in self?.fail($0) }
            add(pad, name: "gesture", row: 6, column: i, columns: 3) { ["action": "gesture", "frames": pad.frames] }
        }
        let capture = popup(["캡처", "화면 캡처", "가이드 캡처"], label: "캡처 · 메뉴에서 바로 실행", pullsDown: true)
        add(capture, name: "screenshot", row: 7, column: 0) { ["action": "screenshot", "guides": capture.indexOfSelectedItem == 2] }
        status.isBordered = false; status.setAccessibilityLabel("활동과 도구 응답")
        bind(status) { [weak self] in
            guard let self, self.status.isEnabled else { return }
            if self.inspectionPresentation { self.selectResults(true); self.focusInspection() } else { self.showResponse(from: self.status) }
        }
        add(status, name: "report", row: 7, column: 1)
        configureReport(); updateInteraction()
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let inspectionEscapeMonitor { NSEvent.removeMonitor(inspectionEscapeMonitor) } }

    @objc private func dispatchControl(_ sender: NSControl) { handlers[ObjectIdentifier(sender)]?() }
    private func bind(_ control: NSControl, _ work: @escaping () -> Void) {
        control.target = self; control.action = #selector(dispatchControl(_:)); handlers[ObjectIdentifier(control)] = work
    }
    private func button(_ title: String) -> NSButton {
        let c = Self.stdButton(title); c.isBordered = false; c.font = .systemFont(ofSize: 12, weight: .medium); return c
    }
    private func popup(_ titles: [String], label: String, pullsDown: Bool = false) -> NSPopUpButton {
        let c = NSPopUpButton(frame: .zero, pullsDown: pullsDown)
        c.addItems(withTitles: titles); c.isBordered = false; c.setAccessibilityLabel(label); return c
    }
    private func field(_ title: String) -> NSTextField {
        let c = NSTextField(string: ""); c.placeholderString = title; c.setAccessibilityLabel(title)
        c.isBordered = false; c.drawsBackground = false; c.font = .systemFont(ofSize: 12); c.lineBreakMode = .byTruncatingTail
        (c.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false; return c
    }
    private func add(_ control: NSControl, name: String, row: Int, column: Int, columns: Int = 2, span: Int = 1,
                     build: (() throws -> [String: Any])? = nil) {
        if build != nil { control.target = self; control.action = #selector(execute(_:)) }
        let content = NSView(); content.addSubview(control)
        let glass = SimulatorGlassView(content: content)
        glass.layoutContent = { [weak self, weak control] b in guard let self, let control else { return }; self.layout(control, in: b); self.finishTransitionIfReady() }
        glass.setAccessibilityElement(false); addSubview(glass)
        components.append(Component(glass: glass, control: control, name: name, row: row, column: column, columns: columns, span: span, build: build))
    }

    func useInspectionPresentation() {
        inspectionPresentation = true
        if inspectionEscapeMonitor == nil {
            inspectionEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.acceptsInput, event.keyCode == 53, event.window === self.window else { return event }
                let resp = self.window?.firstResponder as? NSView, owner = (resp as? NSTextView)?.delegate as? NSView
                guard resp?.isDescendant(of: self) == true || owner?.isDescendant(of: self) == true else { return event }
                if self.browser.isPicking { self.browser.endPick(); self.focusInspection() } else { self.onCloseInspection() }
                return nil
            }
        }
        [browser, viewHierarchy, basicInspection, section].forEach { addSubview($0) }
        viewHierarchy.isHidden = true
        viewHierarchy.setAvailability(false, reason: "뷰 구조 캡처를 사용할 수 없습니다. 앱 정지 후 복구를 확인할 수 없어 실행하지 않습니다.")
        bind(basicInspection) { [weak self] in self?.advancedInspection = false; self?.selectResults(false) }
        bind(section) { [weak self] in guard let self else { return }; self.showInspectionSection(self.section.selectedSegment) }
        section.selectedSegment = 0; section.setAccessibilityLabel("검사 작업 영역")
        browser.onSelection = { [weak self] in self?.onInspectionSelection($0) }
        browser.onPickMode = { [weak self] in self?.onInspectionPickMode($0) }
        browser.onPress = { [weak self] in self?.submit(["action": "press", "inspectionElement": $0, "inspectionPid": $1]) }
        browser.onTap = { [weak self] in self?.submit(["action": "tap", "inspectionElement": $0, "inspectionPid": $1]) }
        browser.onAXAction = { [weak self] in self?.submit(["action": "axAction", "ax": $0]) }
        browser.onOpen3D = { [weak self] in self?.onOpen3D() }
        browser.onRefresh = { [weak self] in self?.refreshInspection() }
        browser.onAdvanced = { [weak self] in self?.advancedInspection = $0; self?.selectResults(false) }
        for item in components {
            item.glass.usesGlass = false
            if Self.hiddenInInspection.contains(item.name) { item.glass.isHidden = true; continue }
            guard let field = item.control as? NSTextField else { continue }
            let title = item.name == "views" ? "UIView 검사 · 앱 복구 확인 전 사용 불가"
                : (field.placeholderString ?? "").replacingOccurrences(of: " ⏎", with: "")
            let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 11, weight: .medium)
            item.glass.content.addSubview(label); inspectionLabels[field] = label; field.isBordered = true; field.drawsBackground = true
        }
        selectResults(false); needsLayout = true
    }
    func selectResults(_ selected: Bool) { showInspectionSection(selected ? 2 : 0) }
    private func showInspectionSection(_ segment: Int) {
        guard inspectionPresentation else { return }
        report.close(); resultsSelected = segment == 2; hierarchySelected = segment == 1; section.selectedSegment = segment
        browser.suspendSelection(); onInspectionSelection(nil); reportBody.removeFromSuperview()
        if resultsSelected { addSubview(reportBody) } else { reportRoot.addSubview(reportBody); reportBody.frame = reportRoot.bounds }
        continueResult.isHidden = resultsSelected
        let showAdv = segment == 0 && advancedInspection
        for item in components { item.glass.isHidden = !showAdv || Self.hiddenInInspection.contains(item.name) }
        basicInspection.isHidden = !showAdv; browser.isHidden = segment != 0 || advancedInspection; viewHierarchy.isHidden = !hierarchySelected
        if hierarchySelected { viewHierarchy.focusTree() }
        needsLayout = true; layoutSubtreeIfNeeded(); updateInteraction()
    }
    func pickInspection(at point: CGPoint) { browser.pick(at: point) }
    func endInspectionPick() { browser.endPick() }
    func invalidateInspection() { cancelPendingAXRead(); browser.invalidate(); viewHierarchy.invalidate() }
    func cancelPendingAXRead() { browser.cancelRead(); inspectionReadGeometry = nil }
    func refreshInspection() { if inspectionPresentation && acceptsInput && !busy && !manualPending { submit(["action": "axSnapshot", "inspection": true]) } }
    func focusInspection() {
        window?.makeKey()
        if hierarchySelected { viewHierarchy.focusTree(); return }
        if !resultsSelected && !advancedInspection { browser.focusList(); return }
        if let first: NSView = resultsSelected ? result : components.first(where: { !$0.glass.isHidden && $0.control is NSTextField })?.control {
            window?.makeFirstResponder(first)
        }
    }
    func setFloatingPresentation(_ visible: Bool) {
        if !visible { viewHierarchy.invalidate(); cancelPendingAXRead() }
        expanded = visible; isHidden = !visible; transitioning = false; animationVersion += 1
        settlement?.cancel(); settlement = nil; transitionCompletion = nil
        report.close(); clipsToBounds = true; needsLayout = true; updateInteraction()
    }
    func updateScreen(_ size: CGSize, name: String, foldable: Bool, rotation: String = "rot0", screenID: String = "", guestRotation: String = "") {
        let geometry = "\(name)|\(screenID)|\(size)|\(rotation)|\(guestRotation)"
        if geometry != inspectionGeometry { viewHierarchy.invalidate(); browser.invalidate(); inspectionGeometry = geometry }
        let ctx = "\(name) · \(Int(size.width))×\(Int(size.height))pt"
        viewHierarchy.setContext(ctx); browser.setContext(ctx)
        screenSize = size; angleGlass?.isHidden = inspectionPresentation || !foldable
        for item in components { (item.control as? SimulatorGesturePad)?.screenSize = size }
        if let orientationControl, !orientationControl.isHighlighted {
            orientationControl.selectItem(at: ["rot0": 0, "rot180": 3, "rot90": foldable ? 1 : 2, "rot270": foldable ? 2 : 1][rotation] ?? 0)
        }
        needsLayout = true
    }
    func updateAngle(_ degrees: Double) {
        guard !angle.isHighlighted, !manualPending else { return }
        angle.doubleValue = degrees; angleLabel.stringValue = "접기 · \(Int(degrees))°"
    }

    private func frames() -> [CGRect] {
        guard inspectionPresentation else {
            return components.map { simulatorToolboxFrame(row: $0.row, column: $0.column, columns: $0.columns, span: $0.span, in: bounds.size, lcd: retractionLCD, expanded: expanded) }
        }
        let fields = components.filter { !$0.glass.isHidden && $0.control is NSTextField }
        let pads = components.filter { $0.control is SimulatorGesturePad }, w = max(1, bounds.width - 24)
        return components.map { item in
            if let i = fields.firstIndex(where: { $0.control === item.control }) { return CGRect(x: 12, y: bounds.height - 132 - CGFloat(i) * 58, width: w, height: 54) }
            if let i = pads.firstIndex(where: { $0.control === item.control }) { return CGRect(x: 12 + CGFloat(i) * (w / 3), y: bounds.height - 438, width: w / 3 - 8, height: 64) }
            return CGRect(x: item.name == "screenshot" ? 12 : 20 + w / 2, y: bounds.height - 494, width: w / 2 - 8, height: 44)
        }
    }
    override func layout() {
        super.layout()
        guard bounds.width >= 72, bounds.height > 0 else { return }
        if inspectionPresentation {
            let body = CGRect(x: 0, y: 0, width: bounds.width, height: max(1, bounds.height - 44))
            basicInspection.frame = CGRect(x: 12, y: bounds.height - 72, width: bounds.width - 24, height: 26)
            viewHierarchy.frame = body; browser.frame = body
            section.frame = CGRect(x: 12, y: bounds.height - 38, width: max(1, bounds.width - 24), height: 28)
            if resultsSelected { reportBody.frame = CGRect(x: 12, y: 12, width: max(1, bounds.width - 24), height: max(1, bounds.height - 58)) }
        }
        let targets = frames()
        if transitioning && targets != animationTargets { animateFrames(targets) }
        for (i, item) in components.enumerated() { if !transitioning { item.glass.frame = targets[i] }; item.glass.layoutSubtreeIfNeeded() }
        updateInteraction()
    }
    private func layout(_ control: NSControl, in b: CGRect) {
        if control === angle {
            let sH = min(24, max(0, (b.height - 6) / 2)), lH = min(18, max(0, b.height - sH - 6))
            angle.controlSize = b.height < 52 ? .small : .regular
            angle.frame = CGRect(x: 10, y: 2, width: max(0, b.width - 20), height: sH)
            angleLabel.frame = CGRect(x: 12, y: b.height - 2 - lH, width: max(0, b.width - 24), height: lH)
        } else if let label = inspectionLabels[control] {
            label.frame = CGRect(x: 10, y: b.height - 19, width: max(0, b.width - 20), height: 17)
            control.frame = CGRect(x: 10, y: 4, width: max(0, b.width - 20), height: 26)
        } else {
            let isPad = control is SimulatorGesturePad, h = max(0, min(b.height - 8, isPad ? 48 : 26)), inset: CGFloat = isPad ? 4 : 10
            control.frame = CGRect(x: inset, y: (b.height - h) / 2, width: max(0, b.width - 2 * inset), height: h)
        }
        control.needsDisplay = true
    }
    override func resizeSubviews(withOldSize oldSize: NSSize) { super.resizeSubviews(withOldSize: oldSize); needsLayout = true }
    override func hitTest(_ point: NSPoint) -> NSView? { acceptsInput && bounds.contains(convert(point, from: superview)) ? super.hitTest(point) : nil }

    private func updateInteraction() {
        onAvailabilityChanged(busy || manualPending)
        for item in components {
            let visible = acceptsInput && !item.glass.isHidden && bounds.contains(item.glass.frame)
            item.glass.setAccessibilityHidden(!visible); item.control.setAccessibilityHidden(!visible); item.control.refusesFirstResponder = !visible
            item.control.isEnabled = (!inspectionPresentation || item.name != "views") && visible && (item.build == nil || item.control is NSTextField || (!busy && !manualPending))
        }
    }
    func animateExpansion(_ open: Bool, animated: Bool, completion: @escaping () -> Void) {
        layoutSubtreeIfNeeded(); expanded = open; transitioning = true; animationRequested = animated
        transitionCompletion = completion; clipsToBounds = true; report.close(); updateInteraction(); animateFrames(frames())
    }
    private func finishTransitionIfReady() {
        guard transitioning, animationCompleted, expanded || glassIsRetracted else { return }
        transitioning = false; settlement?.cancel(); settlement = nil; clipsToBounds = !expanded; needsLayout = true; updateInteraction()
        let completion = transitionCompletion; transitionCompletion = nil; completion?()
    }
    private func animateFrames(_ targets: [CGRect]) {
        settlement?.cancel(); settlement = nil; animationVersion += 1
        let version = animationVersion; animationTargets = targets; animationCompleted = false
        var remaining = components.count
        let finished = { [weak self] in
            guard let self, self.animationVersion == version else { return }
            remaining -= 1; guard remaining == 0 else { return }
            self.animationCompleted = true; self.finishTransitionIfReady()
        }
        let animate = animationRequested && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if #available(macOS 15, *), animate {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.animationVersion == version, self.transitioning else { return }
                for (i, item) in self.components.enumerated() { item.glass.frame = targets[i] }
                self.animationCompleted = true; self.finishTransitionIfReady()
            }
            settlement = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: work)
        }
        for (i, item) in components.enumerated() {
            if #available(macOS 15, *), animate, !item.glass.isHidden {
                let m = SimulatorToolboxMotion(row: item.row, column: item.column)
                NSAnimationContext.animate(.spring(duration: m.duration, bounce: m.bounce).delay(m.delay)) { item.glass.frame = targets[i] } completion: { finished() }
            } else { item.glass.frame = targets[i]; item.glass.layoutSubtreeIfNeeded(); finished() }
        }
    }

    func start(_ activity: SimulatorToolActivity) {
        if activity.inspectionRead && inspectionReadGeometry != nil { browser.beginRead() }
        else if activity.action != "axAction" { browser.invalidate() }
        viewHierarchy.invalidate(); current = activity.id; busy = true; result.string = "응답 대기 중…"
        resetResultControls(); status.title = "사용 중 · " + activity.title; argumentsLabel.stringValue = "\(activity.source) · \(activity.summary)"
        for item in components where item.build != nil { item.glass.tint = item.name == activity.action || item.name == activity.control ? .controlAccentColor : nil }
        updateInteraction()
    }
    @discardableResult func finish(_ activity: SimulatorToolActivity, response: [String: Any]) -> Bool {
        if current == nil { start(activity) }
        guard current == activity.id else { return false }
        busy = false; if activity.source == "직접 조작" { manualPending = false }
        let failed = response["isError"] as? Bool == true, message = toolboxResponseText(response)
        if activity.inspectionRead, inspectionReadGeometry != nil {
            let data = (response["structuredContent"] as? [String: Any])?["inspection"] as? [String: Any]
            let sameGeom = inspectionReadGeometry == inspectionGeometry
            inspectionScope = sameGeom && !failed ? data?["scope"] as? [String: Any] : nil
            let valid = sameGeom && !failed && inspectionScope != nil && (activity.action != "axSnapshot" || data?["axSnapshot"] is [String: Any])
            let err = failed ? message : inspectionScope == nil && sameGeom ? "대상 화면 정보를 확인하지 못했습니다. 새로 읽으세요." : "화면이 바뀌었습니다. 새로 읽으세요."
            browser.finishRead(valid ? data : nil, error: err); inspectionReadGeometry = nil
        }
        if activity.action == "axAction" { browser.finishAXAction(response) }
        if inspectionPresentation && !activity.inspectionRead && activity.action != "axAction" { browser.completeAction(failed: failed, message: message ?? "") }
        let state = failed ? "실패" : "응답 완료"
        status.title = "\(state) · \(activity.title)"
        history = Array((["\(state) · \(activity.source) · \(activity.title)"] + history).prefix(8))
        recent.stringValue = "최근 활동\n" + history.joined(separator: "\n")
        result.string = activity.action == "window" && !failed ? "LCD 창 열림" : (message ?? "")
        clearImages(); var imageLabel = "캡처 결과"
        for item in response["content"] as? [[String: Any]] ?? [] {
            if let text = item["text"] as? String { imageLabel = String(text.suffix(300)); continue }
            guard item["type"] as? String == "image", let encoded = item["data"] as? String,
                  let data = Data(base64Encoded: encoded), let image = NSImage(data: data) else { continue }
            let pic = NSImageView(); pic.image = image; pic.imageScaling = .scaleProportionallyUpOrDown; pic.setAccessibilityLabel(imageLabel)
            let cap = NSTextField(wrappingLabelWithString: imageLabel); cap.font = .systemFont(ofSize: 11)
            images.addArrangedSubview(cap); images.addArrangedSubview(pic)
            NSLayoutConstraint.activate([pic.heightAnchor.constraint(equalToConstant: 180), pic.widthAnchor.constraint(equalTo: images.widthAnchor)])
        }
        for item in components { item.glass.tint = failed && item.control === status ? .systemRed : nil }
        updateInteraction()
        let canRetry = failed && activity.source == "직접 조작" && lastManual != nil
        let canPaste = canRetry && lastManual?["action"] as? String == "type"
        let menu = NSMenu()
        if canRetry {
            simulatorAddMenuItem(menu, "같은 입력으로 재시도") { [weak self] in if let m = self?.lastManual { self?.submit(m, fromChrome: true) } }
            if canPaste { simulatorAddMenuItem(menu, "같은 글자 붙여넣기…") { [weak self] in self?.recoverTextInput() } }
        }
        status.menu = menu; retryButton.isHidden = !canRetry; pasteRecovery.isHidden = !canPaste
        NSAccessibility.post(element: status, notification: .valueChanged)
        return true
    }
    func submitFromChrome(_ arguments: [String: Any]) { submit(arguments, fromChrome: true) }
    func showResponse() { if status.isEnabled { inspectionPresentation ? (selectResults(true), focusInspection()).0 : showResponse(from: status) } }
    func showResponse(from anchor: NSView) {
        guard !report.isShown else { report.close(); return }
        if resultsSelected { selectResults(false) }
        reportBody.frame = reportRoot.bounds
        if let screen = anchor.window?.screen { report.contentSize = CGSize(width: min(380, screen.visibleFrame.width - 32), height: min(500, screen.visibleFrame.height - 48)) }
        report.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let onPresentReport { onPresentReport(report, anchor, result) } else { report.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxX) }
    }
    private func submit(_ input: [String: Any], fromChrome: Bool = false) {
        var args = input
        if args["inspectionElement"] != nil && args["inspectionScope"] == nil { args["inspectionScope"] = inspectionScope }
        guard (fromChrome || acceptsInput), !busy, !manualPending else { return }
        if args["action"] as? String == "axSnapshot" || (args["action"] as? String == "describe" && args["inspection"] as? Bool == true) {
            inspectionReadGeometry = inspectionGeometry; browser.beginRead()
        }
        lastManual = args; manualPending = true; status.title = "대기 중 · 직접 조작"; updateInteraction(); onRun(args)
    }
    @objc private func execute(_ sender: NSControl) {
        guard acceptsInput, sender.isEnabled, !busy, !manualPending else { return }
        do {
            guard let args = try components.first(where: { $0.control === sender })?.build?() else { return }
            if let action = args["action"] as? String, ["views", "paste"].contains(action), !confirmAction(action) { return }
            submit(args)
        } catch { fail(error) }
    }
    private func fail(_ error: Error) {
        status.title = "입력 오류"; result.string = error.localizedDescription; argumentsLabel.stringValue = "미전송 · 입력 내용을 확인하세요"
        lastManual = nil; resetResultControls(); if inspectionPresentation { selectResults(true) }
    }
    private func resetResultControls() { clearImages(); retryButton.isHidden = true; pasteRecovery.isHidden = true; status.menu = nil }
    private func clearImages() { for c in images.arrangedSubviews { images.removeArrangedSubview(c); c.removeFromSuperview() } }
    private func recoverTextInput() {
        guard !busy, !manualPending, let text = lastManual?["text"] as? String, !text.isEmpty, confirmAction("paste") else { return }
        submit(["action": "paste", "text": text], fromChrome: true)
    }
    private func configureReport() {
        retryButton.isHidden = true; pasteRecovery.isHidden = true
        bind(retryButton) { [weak self] in if let m = self?.lastManual { self?.submit(m, fromChrome: true) } }
        bind(pasteRecovery) { [weak self] in self?.recoverTextInput() }
        bind(continueResult) { [weak self] in self?.report.close(); self?.onShowPersistentResult() }
        configureReadOnlyTextView(result, font: .monospacedSystemFont(ofSize: 11, weight: .regular),
                                  label: "도구 응답", text: "아직 응답이 없습니다. 검사나 기기 조작 후 여기에서 확인하세요.")
        images.orientation = .vertical; images.alignment = .leading; recent.font = .systemFont(ofSize: 11)
        let stack = toolboxVStack([continueResult, argumentsLabel, retryButton, pasteRecovery, toolboxScroll(result, height: 220), images, recent])
        let scroll = toolboxScroll(stack, frame: CGRect(x: 0, y: 0, width: 380, height: 500), inset: 12)
        for c in stack.arrangedSubviews { c.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        reportBody = scroll; scroll.autoresizingMask = [.width, .height]; reportRoot.addSubview(scroll)
        let vc = NSViewController(); vc.view = reportRoot; report.contentViewController = vc; report.behavior = .transient
    }
    private static func confirm(_ action: String) -> Bool {
        let a = NSAlert(), v = action == "views"
        a.messageText = v ? "전면 앱을 잠시 정지하고 검사할까요?" : "기기에 붙여넣을까요?"
        a.informativeText = v ? "UIView 검사 동안 앱이 약 20초간 멈춥니다." : "Mac과 부팅된 다른 기기의 클립보드에도 전달됩니다. iOS에서 붙여넣기 허용이 필요할 수 있습니다."
        a.addButton(withTitle: "실행"); a.addButton(withTitle: "취소")
        return a.runModal() == .alertFirstButtonReturn
    }
}

/// Browsing is read-only. Only the explicit tap button sends input to the guest.
final class SimulatorElementBrowser: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static func btn(_ title: String) -> NSButton { NSButton(title: title, target: nil, action: nil) }
    private static func vStack(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let s = NSStackView(views: views); s.orientation = .vertical; s.alignment = .leading; s.spacing = spacing; return s
    }
    private static func pinnedScroll(_ doc: NSView, minH: CGFloat, prefH: CGFloat) -> NSScrollView {
        let sv = NSScrollView(); sv.hasVerticalScroller = true; sv.documentView = doc; doc.translatesAutoresizingMaskIntoConstraints = false
        let pref = sv.heightAnchor.constraint(equalToConstant: prefH); pref.priority = .defaultHigh
        NSLayoutConstraint.activate([doc.widthAnchor.constraint(equalTo: sv.contentView.widthAnchor),
                                     doc.leadingAnchor.constraint(equalTo: sv.contentView.leadingAnchor),
                                     doc.topAnchor.constraint(equalTo: sv.contentView.topAnchor),
                                     sv.heightAnchor.constraint(greaterThanOrEqualToConstant: minH), pref])
        return sv
    }
    private static func rect(_ row: [String: Any]) -> CGRect {
        let n: (String) -> Double = { (row[$0] as? NSNumber)?.doubleValue ?? 0 }
        return CGRect(x: n("x"), y: n("y"), width: n("width"), height: n("height"))
    }

    var onSelection: (CGRect?) -> Void = { _ in }, onAXAction: ([String: Any]) -> Void = { _ in }
    var onPickMode: (Bool) -> Void = { _ in }, onAdvanced: (Bool) -> Void = { _ in }
    var onPress: ([String: Any], Int) -> Void = { _, _ in }, onTap: ([String: Any], Int) -> Void = { _, _ in }
    var onRefresh: () -> Void = {}, onOpen3D: () -> Void = {}
    private var axExpiry: DispatchWorkItem?, axSnapshot: SimulatorAXUISnapshot?, axNode: SimulatorAXUINode?
    private var axBinding: (capture: String, node: String)?, axReceipt: String?, axExpected: SimulatorAXScalar?
    private var handlers: [ObjectIdentifier: () -> Void] = [:], elements: [[String: Any]] = [], visible: [[String: Any]] = []
    private let valueDraft = NSTextField(string: ""), axCustom = NSPopUpButton(), filter = NSSearchField(), table = NSTableView()
    private let axApply = btn("값 적용"), axRestore = btn("이 변경 복원"), axIncrement = btn("증가"), axDecrement = btn("감소"), axRunCustom = btn("선택한 사용자 동작 실행")
    private let refresh = btn("화면 요소 새로 읽기"), pickButton = btn("화면에서 선택"), press = btn("접근성 동작 실행 (AXPress)"), tap = btn("선택한 위치 탭")
    private let target = NSTextField(wrappingLabelWithString: "현재 LCD · 전면 앱")
    private let state = NSTextField(wrappingLabelWithString: "화면 요소를 읽으려면 새로 읽기를 누르세요.")
    private let details = NSTextField(wrappingLabelWithString: "목록에서 요소를 선택하세요. 선택만으로 기기를 조작하지 않습니다.")
    private var pid = 0, picking = false, fresh = false, pending = false, context = "현재 LCD"
    var isPicking: Bool { picking }

    @objc private func dispatch(_ sender: NSControl) { handlers[ObjectIdentifier(sender)]?() }
    private func bind(_ control: NSControl, enabled: Bool = false, _ work: @escaping () -> Void) {
        control.target = self; control.action = #selector(dispatch(_:)); control.isEnabled = enabled; handlers[ObjectIdentifier(control)] = work
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let open3D = Self.btn("3D 뷰 검사…"), advanced = Self.btn("전문 도구…")
        bind(refresh, enabled: true) { [weak self] in self?.onRefresh() }
        bind(pickButton) { [weak self] in self?.togglePick() }
        bind(tap) { [weak self] in self?.runRowAction(isPress: false) }
        bind(press) { [weak self] in self?.runRowAction(isPress: true) }
        bind(advanced, enabled: true) { [weak self] in self?.onAdvanced(true) }
        bind(open3D, enabled: true) { [weak self] in self?.onOpen3D() }
        bind(axIncrement) { [weak self] in self?.sendAX("increment") }
        bind(axDecrement) { [weak self] in self?.sendAX("decrement") }
        bind(axApply) { [weak self] in
            guard let self, let expected = self.axExpected else { return }
            do { let v = try expected.draft(self.valueDraft.stringValue); self.sendAX("setValue", extra: ["expected": expected.wire, "value": v.wire]) }
            catch { self.state.stringValue = "자료형이 맞지 않습니다. boolean은 true 또는 false, number는 유한 수를 입력하세요." }
        }
        bind(axRestore) { [weak self] in
            guard let self, let receipt = self.axReceipt else { return }
            self.fresh = true; self.sendAX("restore", extra: ["handle": receipt]); self.axReceipt = nil
        }
        bind(axCustom) { [weak self] in
            guard let self else { return }
            self.axRunCustom.isEnabled = self.fresh && !self.pending && self.axCustom.isEnabled && self.selectedCustomHandle != nil
        }
        bind(axRunCustom) { [weak self] in
            guard let self, self.axRunCustom.isEnabled, let h = self.selectedCustomHandle else { return }
            self.sendAX("custom", extra: ["handle": h])
        }
        valueDraft.identifier = NSUserInterfaceItemIdentifier("axValueDraft"); valueDraft.placeholderString = "적용할 값"; valueDraft.isEnabled = false
        filter.placeholderString = "목록 필터 (선택 사항)"; filter.delegate = self; filter.setAccessibilityLabel("읽은 화면 요소 필터")
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("element")))
        table.headerView = nil; table.rowHeight = 46; table.delegate = self; table.dataSource = self
        table.allowsEmptySelection = true; table.setAccessibilityLabel("화면 요소 · 방향키로 선택")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        let buttons = NSStackView(views: [refresh, pickButton]); buttons.spacing = 8
        let detailScroll = Self.pinnedScroll(details, minH: 40, prefH: 100)
        let editStack = Self.vStack([Self.vStack([tap, press]), NSStackView(views: [axIncrement, axDecrement]),
                                     axCustom, axRunCustom, valueDraft, NSStackView(views: [axApply, axRestore]), open3D, advanced])
        let edits = Self.pinnedScroll(editStack, minH: 80, prefH: 160)
        let stack = Self.vStack([target, buttons, filter, state, scroll, detailScroll, edits], spacing: 10)
        addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100)])
        for v in [target, filter, state, scroll, detailScroll, edits] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        target.font = .systemFont(ofSize: 13, weight: .semibold); state.font = .systemFont(ofSize: 11); details.font = .systemFont(ofSize: 11)
        for v in [target, state, filter] as [NSView] { v.setContentCompressionResistancePriority(.required, for: .vertical) }
        details.maximumNumberOfLines = 0
    }
    required init?(coder: NSCoder) { fatalError() }

    func suspendSelection() { endPick(); table.deselectAll(nil); onSelection(nil) }
    func endPick() { guard picking else { return }; picking = false; pickButton.title = "화면에서 선택"; onPickMode(false) }
    private func togglePick() {
        if picking { endPick(); return }
        guard fresh else { return }
        picking = true; pickButton.title = "화면 선택 종료 (Esc)"; onPickMode(true)
        state.stringValue = "LCD에서 위치를 고르세요. 터치를 보내지 않습니다. Esc로 종료합니다."
    }
    func pick(at point: CGPoint) {
        guard fresh, picking else { return }
        visible = elements.filter { Self.rect($0).contains(point) }.sorted { ($0["depth"] as? Int ?? 0) > ($1["depth"] as? Int ?? 0) }
        table.deselectAll(nil); table.reloadData(); onSelection(nil)
        state.stringValue = visible.isEmpty ? "이 위치에 읽은 AX 요소가 없습니다. 새로 읽거나 다른 위치를 고르세요."
            : "이 위치의 AX 프레임 후보 \(visible.count)개 · 목록에서 직접 선택하세요."
    }
    func completeAction(failed: Bool, message: String) {
        invalidate(failed ? "실행 실패 · " + message : "실행 완료 · 화면 요소를 새로 읽어 다음 대상을 선택하세요.")
    }
    func cancelRead() { pending = false; refresh.isEnabled = true; invalidate() }
    func focusList() { window?.makeFirstResponder(table) }
    func setContext(_ value: String) { guard context != value else { return }; context = value; target.stringValue = value + " · 전면 앱" }
    func invalidate(_ message: String = "화면이 바뀌었을 수 있습니다. 새로 읽고 선택하세요.") {
        axExpiry?.cancel(); axExpiry = nil; pending = false; fresh = false; endPick()
        pickButton.isEnabled = false; table.deselectAll(nil); clearActionSelection()
        details.stringValue = "선택을 해제했습니다. 새로 읽고 목록에서 선택하세요."; state.stringValue = message
    }
    func beginRead() { invalidate("화면 요소 읽는 중…"); pending = true; refresh.isEnabled = false }
    private func failRead(_ message: String) { elements = []; applyFilter(); invalidate(message) }
    func finishRead(_ data: [String: Any]?, error: String?) {
        pending = false; refresh.isEnabled = true
        guard let data, let rows = data["elements"] as? [[String: Any]], let pid = (data["pid"] as? NSNumber)?.intValue else {
            failRead(error ?? "요소를 읽지 못했습니다. 연결과 권한을 확인하고 다시 읽으세요."); return
        }
        axSnapshot = nil
        if let wire = data["axSnapshot"] as? [String: Any] {
            do { axSnapshot = try SimulatorAXUISnapshot(wire) } catch { failRead("AX snapshot validation failed"); return }
        }
        self.pid = pid; elements = rows.filter { $0["offScreen"] as? Bool != true }
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        target.stringValue = "\(context) · \(data["app"] as? String ?? "전면 앱") · \(stamp)에 읽음"
        fresh = true; pickButton.isEnabled = true; applyFilter()
        if let snapshot = axSnapshot, let expiry = snapshot.expiresMonotonicNS {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.axSnapshot?.captureID == snapshot.captureID else { return }
                self.invalidate("expiredCapture · 캡처 보관 시간이 지났습니다. 새로 읽으세요.")
            }
            axExpiry = work; DispatchQueue.main.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: expiry), execute: work)
        }
    }
    private func name(_ row: [String: Any]) -> String {
        ["label", "value", "identifier"].compactMap { row[$0] as? String }.first { !$0.isEmpty } ?? "이름 없는 요소"
    }
    private func applyFilter() {
        let q = filter.stringValue
        visible = q.isEmpty ? elements : elements.filter { r in ["label", "value", "identifier", "role"].contains { (r[$0] as? String ?? "").localizedCaseInsensitiveContains(q) } }
        table.deselectAll(nil); table.reloadData(); clearActionSelection()
        state.stringValue = !fresh ? "이 목록은 이전 화면입니다. 새로 읽은 뒤 선택하세요."
            : elements.isEmpty ? "이 화면에서 접근성 요소를 얻지 못했습니다. 새로 읽거나 LCD를 직접 조작하세요."
            : visible.isEmpty ? "필터에 맞는 요소가 없습니다. 필터를 지워 보세요." : "화면 요소 \(visible.count)개 · 선택 후 위치를 확인하세요."
    }
    func controlTextDidChange(_ obj: Notification) { applyFilter() }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = visible[row], indent = String(repeating: "  ", count: min(6, item["depth"] as? Int ?? 0))
        let text = NSTextField(wrappingLabelWithString: "\(indent)\(name(item))\n\(item["role"] as? String ?? "")\(item["inside"] as? Bool == true ? " · 화면 안" : " · 일부만 보임")")
        text.font = .systemFont(ofSize: 12); text.maximumNumberOfLines = 2; return text
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard visible.indices.contains(table.selectedRow) else { clearActionSelection(); return }
        resetAXSelection()
        let row = visible[table.selectedRow], r = Self.rect(row)
        if let snapshot = axSnapshot, let id = row["nodeID"] as? String, let node = snapshot.nodes[id] {
            axNode = node; axExpected = node.value; axCustom.removeAllItems()
            axCustom.addItem(withTitle: "사용자 동작 선택…"); axCustom.lastItem?.isEnabled = false
            for item in node.custom { axCustom.addItem(withTitle: "\(item.name.text) · \(item.handle)"); axCustom.lastItem?.representedObject = item.handle }
            axCustom.selectItem(at: 0)
            let can: (String) -> Bool = { self.fresh && !self.pending && node.operations.contains($0) }
            valueDraft.stringValue = node.value?.text ?? "값 제공 안 됨"
            valueDraft.isEnabled = fresh && node.operations.contains("setValue") && node.value != nil
            press.isEnabled = can("press"); tap.isEnabled = false
            axIncrement.isEnabled = can("increment"); axDecrement.isEnabled = can("decrement")
            axCustom.isEnabled = can("custom") && !node.custom.isEmpty; axApply.isEnabled = fresh && !pending && valueDraft.isEnabled
            var lines = [snapshot.summary, "Node: \(node.id)", "Parent: \(node.parent ?? "root")", "Ordered children: \(node.children.joined(separator: ", "))"]
                + node.fields.keys.sorted().map { "\($0): [\(node.fields[$0]!.status)] \(node.fields[$0]!.text)" }
                + [node.reasons.joined(separator: "\n")]
            if node.value == nil { lines.append("값 초안 사용 불가 · 값을 제공하지 않거나 보호 상태가 확인되지 않았습니다.") }
            details.stringValue = lines.joined(separator: "\n")
        } else {
            let enabled = row["enabled"] as? Bool, actions = row["actions"] as? [String] ?? []
            let unique = elements.filter { NSDictionary(dictionary: $0).isEqual(to: row) }.count == 1
            var lines = ["✓ 선택: \(name(row))", "중심 \(Int(r.midX)), \(Int(r.midY))pt · 크기 \(Int(r.width))×\(Int(r.height))pt",
                         "탭하면 현재 기기 화면을 조작합니다.", "ID: \(row["identifier"] as? String ?? "") · 값: \(row["value"] as? String ?? "")",
                         "활성: \(enabled.map { $0 ? "예" : "아니요" } ?? "제공되지 않음")"]
            press.isEnabled = fresh && unique && !pending && enabled != false && actions.contains("AXPress")
            tap.isEnabled = fresh && unique && !pending && enabled != false && row["inside"] as? Bool == true && r.width > 0 && r.height > 0
            if !unique { lines.append("동일한 속성의 요소가 여러 개여서 실행할 수 없습니다.") }
            else if enabled == false { lines.append("기기에서 비활성 상태로 제공한 요소입니다.") }
            else if row["inside"] as? Bool != true { lines.append("일부만 보이는 요소는 위치 탭을 보내지 않습니다.") }
            if !actions.contains("AXPress") { lines.append("이 요소는 AXPress를 제공하지 않습니다.") }
            details.stringValue = lines.joined(separator: "\n")
        }
        onSelection(fresh ? r : nil); NSAccessibility.post(element: details, notification: .valueChanged)
    }
    private func runRowAction(isPress: Bool) {
        let btn = isPress ? press : tap
        guard fresh, btn.isEnabled, visible.indices.contains(table.selectedRow) else { return }
        if isPress && axSnapshot != nil { sendAX("press"); return }
        let row = visible[table.selectedRow]
        invalidate(isPress ? "접근성 동작 실행 중…" : "선택한 위치 탭 실행 중…")
        if isPress { onPress(row, pid) } else { onTap(row, pid) }
    }
    private func clearActionSelection() { resetAXSelection(); tap.isEnabled = false; press.isEnabled = false; onSelection(nil) }
    private func resetAXSelection() { disableAXControls(); axBinding = nil; axReceipt = nil; axNode = nil }
    private func disableAXControls() {
        for c in [axApply, axRestore, axIncrement, axDecrement, axRunCustom, valueDraft, axCustom] as [NSControl] { c.isEnabled = false }
    }
    private func sendAX(_ operation: String, extra: [String: Any] = [:]) {
        guard fresh, !pending, let snapshot = axSnapshot, let node = axNode,
              operation == "restore" ? axReceipt != nil : node.operations.contains(operation) else { return }
        var wire: [String: Any] = ["captureID": snapshot.captureID, "nodeID": node.id, "operation": operation]
        wire.merge(extra) { _, new in new }
        guard (try? SimulatorAXEnvelope(wire)) != nil else { state.stringValue = "값의 자료형 또는 동작 입력이 유효하지 않습니다."; return }
        axBinding = (snapshot.captureID, node.id); pending = true; disableAXControls(); press.isEnabled = false; tap.isEnabled = false
        state.stringValue = "AX 동작 응답 대기 중…"; onAXAction(wire)
    }
    func finishAXAction(_ response: [String: Any]) {
        guard let binding = axBinding, let snapshot = axSnapshot, let node = axNode,
              binding.capture == snapshot.captureID, binding.node == node.id else { return }
        pending = false
        let structured = response["structuredContent"] as? [String: Any]
        if let result = structured?["axResult"] as? [String: Any] {
            guard let returned = structured?["axBinding"] as? [String: Any],
                  returned["captureID"] as? String == binding.capture, returned["nodeID"] as? String == binding.node else { return }
            state.stringValue = "AX: \(result["state"] ?? "unknown") · delivery: \(result["delivery"] ?? "unknown") · readback: \(result["readback"] ?? "unavailable")"
            axReceipt = result["restoreReceipt"] as? String
            if let wire = result["readback"] as? [String: Any] { axExpected = try? SimulatorAXScalar(wire) }
            axRestore.isEnabled = axReceipt != nil
        } else {
            let text = (response["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? "응답 없음"
            state.stringValue = "AX 오류 · " + text
        }
        fresh = false; axBinding = nil; refresh.isEnabled = true
    }
    private var selectedCustomHandle: String? {
        guard let handle = axCustom.selectedItem?.representedObject as? String,
              axNode?.custom.contains(where: { $0.handle == handle }) == true else { return nil }
        return handle
    }
}

/// UIKit snapshots remain separate from AX elements and never enable guest actions.
final class SimulatorViewHierarchyBrowser: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private final class Node: NSObject {
        let data: [String: Any], children: [Node]
        init(_ data: [String: Any]) { self.data = data; children = (data["children"] as? [[String: Any]] ?? []).map(Node.init) }
    }
    var onCapture: () -> Void = {}
    private let capture = NSButton(title: "뷰 구조 캡처…", target: nil, action: nil)
    private let state = NSTextField(wrappingLabelWithString: "뷰 구조는 앱 내부의 UIKit 뷰 관계입니다. AX 요소 목록과 다르며 자동으로 캡처하지 않습니다.")
    private let target = NSTextField(wrappingLabelWithString: "현재 LCD · 전면 앱")
    private let properties = NSTextView(), tree = NSOutlineView()
    private var roots: [Node] = [], snapshot: [String: Any]?, context = "현재 LCD", isStale = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        capture.target = self; capture.action = #selector(captureViews); capture.isEnabled = false
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("view"))
        tree.addTableColumn(col); tree.outlineTableColumn = col; tree.headerView = nil; tree.rowHeight = 26; tree.delegate = self; tree.dataSource = self
        tree.setAccessibilityLabel("캡처한 UIKit 뷰 구조 · 좌우 방향키로 펼치기와 접기")
        configureReadOnlyTextView(properties, font: .systemFont(ofSize: 12), label: "선택한 뷰의 캡처 속성",
                                  text: "캡처 후 뷰를 선택하면 클래스·부모·형제 순서·제공된 속성을 확인할 수 있습니다.")
        let scroll = toolboxScroll(tree), detail = toolboxScroll(properties, height: 170)
        let stack = toolboxVStack([target, capture, state, scroll, detail])
        addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80)])
        for v in [target, state, scroll, detail] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        target.font = .systemFont(ofSize: 13, weight: .semibold); state.font = .systemFont(ofSize: 11)
    }
    required init?(coder: NSCoder) { fatalError() }
    func setContext(_ value: String) { guard context != value else { return }; context = value; target.stringValue = value + " · 전면 앱" }
    func setAvailability(_ allowed: Bool, reason: String) { capture.isEnabled = allowed; if !allowed { state.stringValue = reason } }
    func focusTree() { window?.makeFirstResponder(tree) }
    func beginCapture() { capture.isEnabled = false; invalidate(); state.stringValue = "뷰 구조 캡처 중 · 앱이 잠시 멈출 수 있습니다…" }
    func invalidate() { isStale = true; if snapshot != nil { state.stringValue = "이전 캡처 · 현재 화면과 다를 수 있습니다. 새 캡처로 확인하세요." } }
    func finishCapture(_ snapshot: [String: Any]?, error: String?) {
        guard let snapshot, let data = snapshot["roots"] as? [[String: Any]] else { state.stringValue = "캡처 실패 · " + (error ?? "유효한 뷰 구조 응답이 없습니다."); return }
        self.snapshot = snapshot; roots = data.map(Node.init); isStale = false
        target.stringValue = context + " · pid " + String(describing: snapshot["pid"] ?? "?")
        state.stringValue = "\(snapshot["capturedAt"] as? String ?? "캡처 시점 미제공") · \(roots.isEmpty ? "캡처한 창이 없습니다." : "캡처 당시 구조 · 현재 화면과 다를 수 있습니다.")"
        tree.reloadData(); tree.expandItem(nil, expandChildren: false)
        properties.string = "뷰를 선택하세요. 화면 좌표 변환이 제공되지 않은 뷰는 LCD 강조를 표시하지 않습니다."
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? Node)?.children.count ?? roots.count }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { !(item as! Node).children.isEmpty }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? Node)?.children ?? roots)[index] }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let row = (item as! Node).data
        let l = NSTextField(labelWithString: "\(row["className"] as? String ?? "클래스 미제공") · \(row["id"] as? String ?? "ID 미제공")")
        l.font = .systemFont(ofSize: 12); return l
    }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let node = tree.item(atRow: tree.selectedRow) as? Node else { return }
        let row = node.data
        let v: (String) -> String = { guard let val = row[$0], !(val is NSNull) else { return "제공되지 않음" }; return String(describing: val) }
        properties.string = ["✓ \(v("className"))", "캡처 내 ID: \(v("id"))", "부모: \(v("parentID"))", "형제 순서: \(v("siblingIndex"))",
            "frame (superview points): \(v("frame"))", "hidden: \(v("hidden")) · alpha: \(v("alpha"))",
            "AX ID: \(v("accessibilityIdentifier"))", "AX label: \(v("accessibilityLabel"))",
            "LCD 강조 불가 · 화면 좌표와 transform이 확인되지 않았습니다."].joined(separator: "\n") + (isStale ? "\n이전 캡처입니다." : "")
        NSAccessibility.post(element: properties, notification: .valueChanged)
    }
    @objc private func captureViews() { onCapture() }
}
