import AppKit
import MetalKit

struct SimulatorInspectorCallbacks {
    // Root must complete on the main thread. Cancellation is advisory; generations are authoritative.
    var capture: (SimulatorInspectorContext, UInt64, @escaping (Result<SimulatorInspectorCapture, Error>) -> Void) -> Void
    var cancel: (SimulatorInspectorContext, UInt64) -> Void
    var edit: (SimulatorInspectorContext, InspectorCommand, @escaping (Result<[String: Any], Error>) -> Void) -> Void
    var revert: (SimulatorInspectorContext, [String: Any], @escaping (Result<[String: Any], Error>) -> Void) -> Void
    var release: (SimulatorInspectorContext, String?) -> Void
    var restoreHostFocus: () -> Void
    var prepareRecording: ((SimulatorInspectorContext, @escaping (Result<SimulatorInspectorContext, Error>) -> Void) -> Void)? = nil
    static let noop = Self(capture: { _, _, _ in }, cancel: { _, _ in }, edit: { _, _, _ in }, revert: { _, _, _ in }, release: { _, _ in }, restoreHostFocus: {})
}
private final class InspectorDetailStack: NSStackView { override var isFlipped: Bool { true } }

final class SimulatorInspectorWindowController: NSWindowController, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    private static let orbitSteps: [(String, Float, Float)] = [("왼쪽 회전", -0.15, 0), ("오른쪽 회전", 0.15, 0), ("위로 회전", 0, -0.15), ("아래로 회전", 0, 0.15)]
    private static let zoomSteps: [(String, Float)] = [("확대", 0.15), ("축소", -0.15)]
    private static func wrap(_ s: String = "") -> NSTextField { NSTextField(wrappingLabelWithString: s) }
    private static func btn(_ title: String) -> NSButton { NSButton(title: title, target: nil, action: nil) }
    let model: SimulatorInspectorModel
    private var callbacks: SimulatorInspectorCallbacks
    private let tree = NSOutlineView(), search = NSSearchField(), scene = InspectorSceneView(), alpha = NSTextField(string: "")
    private let header = wrap(), status = wrap("캡처를 시작하세요. 캡처 중 앱이 일시 정지할 수 있습니다."), detail = wrap("뷰를 선택하세요.")
    private let result = wrap(), rendererState = wrap(), recordingNotice = wrap("현재 실행 상태가 사라집니다. 기존 실행 인자와 환경 변수는 복원되지 않습니다.")
    private let captureButton = btn("캡처"), cancelButton = btn("취소"), recordingButton = btn("SwiftUI 기록을 켜고 다시 실행")
    private let hidden = NSButton(checkboxWithTitle: "hidden 초안", target: nil, action: nil)
    private let applyHidden = btn("hidden 적용"), applyAlpha = btn("alpha 적용"), revertButton = btn("복원")
    private let depth = NSSlider(value: 12, minValue: 0, maxValue: 80, target: nil, action: nil), candidates = NSPopUpButton()
    private var renderer: SimulatorInspectorRenderer?, timer: Timer?, visible = Set<String>(), candidateIDs: [String] = []
    private var preparingRecording = false, updatingTreeSelection = false, closed = false
    var isClosed: Bool { closed }
    init(context: SimulatorInspectorContext, callbacks: SimulatorInspectorCallbacks) {
        self.model = .init(context: context); self.callbacks = callbacks
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        win.title = "3D 뷰 검사"; win.minSize = NSSize(width: 900, height: 600)
        super.init(window: win); win.delegate = self; build(); renderState()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateGates() }
    }
    required init?(coder: NSCoder) { nil }
    deinit { timer?.invalidate() }
    private func button(_ title: String, _ action: Selector, tag: Int = 0) -> NSButton { let b = NSButton(title: title, target: self, action: action); b.tag = tag; return b }
    private func stack<S: NSStackView>(_ s: S, h: Bool = false) -> S { s.orientation = h ? .horizontal : .vertical; s.alignment = h ? .centerY : .leading; s.spacing = 8; return s }
    private func stack(_ views: [NSView], h: Bool = false) -> NSStackView { stack(NSStackView(views: views), h: h) }
    private func pinWidth(_ views: [NSView], to p: NSView) { views.forEach { $0.widthAnchor.constraint(equalTo: p.widthAnchor).isActive = true } }
    private func scroll(_ v: NSView, h: Bool = false, inset: CGFloat? = nil) -> NSScrollView {
        let s = NSScrollView(); s.hasVerticalScroller = true; s.hasHorizontalScroller = h; s.documentView = v
        if let inset {
            v.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: s.contentView.leadingAnchor, constant: inset),
                v.topAnchor.constraint(equalTo: s.contentView.topAnchor, constant: inset), v.widthAnchor.constraint(equalTo: s.contentView.widthAnchor, constant: -inset * 2)])
        }
        return s
    }
    private func build() {
        guard let content = window?.contentView else { return }
        let controls: [(NSControl, Selector, String?)] = [
            (captureButton, #selector(captureNow), nil), (cancelButton, #selector(cancelNow), nil), (recordingButton, #selector(prepareRecordingNow), nil),
            (hidden, #selector(draftHidden), nil), (applyHidden, #selector(editHidden), nil), (applyAlpha, #selector(editAlpha), nil),
            (revertButton, #selector(revertNow), nil), (depth, #selector(changeDepth), "표시용 깊이 간격"), (candidates, #selector(chooseCandidate), "겹친 뷰 후보")]
        for (c, act, a11y) in controls { c.target = self; c.action = act; if let a11y { c.setAccessibilityLabel(a11y) } }
        search.placeholderString = "뷰 검색"; search.delegate = self; search.setAccessibilityLabel("뷰 검색")
        tree.columnAutoresizingStyle = .noColumnAutoresizing; tree.headerView = nil; tree.allowsEmptySelection = true; tree.allowsMultipleSelection = false
        let col = NSTableColumn(identifier: .init("view")); col.title = "뷰"; tree.addTableColumn(col); tree.outlineTableColumn = col
        tree.delegate = self; tree.dataSource = self; tree.setAccessibilityLabel("캡처 뷰 계층")
        let treeScroll = scroll(tree, h: true), left = stack([search, treeScroll])
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        pinWidth([search, treeScroll], to: left); treeScroll.heightAnchor.constraint(equalTo: left.heightAnchor, constant: -36).isActive = true
        let orbitRow = stack(Self.orbitSteps.enumerated().map { button($0.element.0, #selector(orbitStep(_:)), tag: $0.offset) }, h: true)
        let zoomRow = stack(Self.zoomSteps.enumerated().map { button($0.element.0, #selector(zoomStep(_:)), tag: $0.offset) } + [button("카메라 초기화", #selector(resetCamera))], h: true)
        let center = stack([rendererState, scene, orbitRow, zoomRow, NSTextField(labelWithString: "표시용 깊이 간격 (pt)"), depth, candidates])
        pinWidth([scene, depth], to: center); scene.heightAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        scene.setContentHuggingPriority(.defaultLow, for: .vertical)
        alpha.placeholderString = "alpha 0…1"; alpha.setAccessibilityLabel("alpha 초안 0부터 1"); alpha.delegate = self
        let editor = stack(InspectorDetailStack(views: [detail, hidden, applyHidden, NSTextField(labelWithString: "alpha 초안"), alpha, applyAlpha, revertButton, result]))
        let right = scroll(editor, inset: 8); right.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true; pinWidth([detail, result], to: editor)
        let split = NSSplitView(); split.isVertical = true; split.dividerStyle = .thin; [left, center, right].forEach(split.addArrangedSubview)
        let root = stack([header, stack([captureButton, cancelButton], h: true), recordingButton, recordingNotice, status, split])
        root.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12), root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 12), root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            split.widthAnchor.constraint(equalTo: root.widthAnchor), split.heightAnchor.constraint(greaterThanOrEqualToConstant: 300)])
        split.setPosition(240, ofDividerAt: 0); split.setPosition(830, ofDividerAt: 1)
        do { renderer = try SimulatorInspectorRenderer(view: scene) } catch { rendererState.stringValue = error.localizedDescription; scene.isHidden = true }
        scene.onPick = { [weak self] in self?.pick($0) }; scene.onOrbit = { [weak self] in self?.orbit($0, $1) }; scene.onZoom = { [weak self] in self?.zoom($0) }
        window?.initialFirstResponder = search
    }
    func updateContext(_ context: SimulatorInspectorContext) {
        precondition(Thread.isMainThread); guard context != model.context else { return }
        revoke(); model.invalidate(context: context); renderState()
    }
    func markStale(reason: String) { precondition(Thread.isMainThread); revoke(); model.invalidate(); status.stringValue = reason; renderState() }
    private func revoke() { callbacks.cancel(model.context, model.generation); callbacks.release(model.context, model.snapshot?.editing?.inspectionID) }
    private func isCurrent(_ g: UInt64) -> Bool { precondition(Thread.isMainThread); return !closed && model.generation == g }
    private func resetCandidates(_ title: String, ids: [String] = []) {
        candidateIDs = ids; candidates.removeAllItems(); candidates.addItem(withTitle: title); candidates.isEnabled = !ids.isEmpty
    }
    @objc private func captureNow() {
        guard model.pending == nil else { return }; revoke()
        guard let g = model.beginCapture() else { return }
        renderer?.releaseCapture(); renderState(); status.stringValue = "캡처 중…"
        callbacks.capture(model.context, g) { [weak self] response in
            guard let self, self.isCurrent(g) else { return }
            do {
                let cap = try response.get(), s = try SimulatorInspectorSnapshot.parse(cap.payload, context: cap.context)
                guard self.model.acceptBoundCapture(s, generation: g) else { throw InspectorFailure.invalid("이전 캡처이거나 검사 대상이 바뀌었습니다. 새로 캡처하세요.") }
                self.renderer?.replace(s)
                let issue = self.renderer.map { $0.textureFailures.isEmpty ? "" : "텍스처 \($0.textureFailures.count)개 사용 불가 · 윤곽 표시" } ?? "3D 사용 불가"
                let hosts = s.swiftUI?.hosts.values.sorted { $0.hostingNodeID < $1.hostingNodeID }.map(\.message) ?? []
                self.rendererState.stringValue = ([issue] + s.renderingLimitations + hosts).filter { !$0.isEmpty }.joined(separator: "\n")
                self.status.stringValue = s.nodes.isEmpty ? "캡처에 뷰가 없습니다." : "\(s.nodes.count)개 뷰 · 선택 없음"
            } catch { self.model.invalidate(); self.status.stringValue = "캡처 실패: \(error.localizedDescription)" }
            self.renderState()
        }
    }
    @objc private func prepareRecordingNow() {
        guard !preparingRecording, model.canPrepareRecording, let action = callbacks.prepareRecording else { return }
        let ctx = model.context; preparingRecording = true
        model.invalidate(); renderer?.releaseCapture(); renderState()
        status.stringValue = "검사 권한을 정리하고 SwiftUI 기록을 준비하는 중…"
        action(ctx) { [weak self] res in
            guard let self else { return }
            self.preparingRecording = false; guard !self.closed else { return }
            switch res {
            case .success(let bound): self.model.invalidate(context: bound); self.status.stringValue = "SwiftUI 기록 설정으로 다시 실행했습니다. 화면이 준비되면 새로 캡처하세요."
            case .failure(let err): self.status.stringValue = err.localizedDescription
            }
            self.renderState()
        }
    }
    @objc private func cancelNow() { revoke(); model.invalidate(); status.stringValue = "취소됨 · 이전 캡처는 읽기 전용"; renderState() }
    private func renderState() {
        resetCandidates("장면을 눌러 뷰 후보 확인"); if model.receipt == nil { result.stringValue = "" }
        header.stringValue = "\(model.context.targetLabel) · 기기 \(model.context.deviceID) · 화면 \(model.context.displayID)\n캡처: \(model.snapshot?.capturedAt ?? "없음")\(model.stale ? " · 오래됨 / 읽기 전용" : "")"
        captureButton.title = model.snapshot == nil ? "캡처" : "새로 캡처"; reloadTree(); renderDetail(); updateGates()
    }
    private func reloadTree() {
        visible = model.snapshot?.visibleIDs(query: search.stringValue) ?? []
        if model.stale { visible = visible.filter { model.snapshot?.kind($0) == .uiKit } }
        let selected = model.selection.flatMap { visible.contains($0) ? $0 : nil }
        updatingTreeSelection = true
        if let s = model.snapshot, let col = tree.outlineTableColumn {
            let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            col.width = max(190, visible.map { id in
                CGFloat((s.nodes[id]?.depth ?? s.swiftUI?.nodes[id]?.depth ?? 0) + 1) * tree.indentationPerLevel + (s.title(id) as NSString).size(withAttributes: [.font: font]).width + 32
            }.max() ?? 190)
        }
        tree.reloadData(); tree.deselectAll(nil); if let selected { reveal(selected) }
        updatingTreeSelection = false; if selected != model.selection { choose(selected) }
    }
    private func updateGates() {
        let showRec = model.canPrepareRecording || preparingRecording
        [recordingButton, recordingNotice].forEach { $0.isHidden = !showRec }
        recordingButton.isEnabled = model.canPrepareRecording && !preparingRecording && callbacks.prepareRecording != nil
        captureButton.isEnabled = model.pending == nil && !model.loading && !preparingRecording
        cancelButton.isEnabled = model.loading || model.pending != nil
        [applyHidden, hidden].forEach { $0.isEnabled = model.canEdit("hidden") }
        [applyAlpha, alpha].forEach { $0.isEnabled = model.canEdit("alpha") }
        revertButton.isEnabled = model.canRevert()
    }
    private func renderDetail() {
        defer { updateGates() }
        renderer?.selection = model.selection; scene.needsDisplay = true; hidden.state = .off; alpha.stringValue = ""
        if let id = model.selection, let n = model.snapshot?.swiftUI?.nodes[id] {
            renderer?.selection = nil; result.stringValue = ""
            let host = model.snapshot?.swiftUI?.hosts[n.hostingNodeID], img = host?.compositeAssetID == nil ? "사용 불가" : "hosting subtree 합성 이미지"
            let props = n.properties.map { "property \($0.id): \($0.original.displayText(limit: 1500))" }.joined(separator: "\n")
            detail.stringValue = "SwiftUI · 읽기 전용\n\(n.typeName.prefix(2000))\nID: \(n.id)\n\(host?.message ?? "")\n소스 위치: 사용 불가\n좌표: 검증되지 않음 · 트리에만 표시\n이미지: \(img)\n\n\(props)"
            return
        }
        guard let id = model.selection, let n = model.snapshot?.nodes[id] else { detail.stringValue = "뷰를 선택하세요."; return }
        let hostNote = model.snapshot?.swiftUI?.hosts[id].map { "\n\($0.message)\n렌더링: \($0.rendering.displayText(limit: 1000))" } ?? ""
        let prov = (n.assetID.flatMap { model.snapshot?.assets[$0]?.provenance } ?? n.unavailableReason ?? "텍스처 없음 · 윤곽만 표시") + hostNote
        let props = n.properties.map { "\($0.name): \($0.name == "snapshotImage" ? "Image payload (see texture provenance)" : $0.value.displayText()) [fetchStatus: \($0.fetchStatus.displayText(limit: 200))]" }.joined(separator: "\n")
        detail.stringValue = "선택: \(n.className)\n\(n.label)\n뷰 ID: \(n.id)\nwindow: \(n.windowID ?? "Unavailable")\nscreen: \(n.screenID ?? "Unavailable")\nhidden: \(n.hidden.map { "\($0)" } ?? "Unavailable") · alpha: \(n.alpha.map { "\($0)" } ?? "Unavailable")\n\(prov)\n\(n.assetID.flatMap { renderer?.textureFailures[$0] } ?? "")\n\n\(props)"
        hidden.state = n.hidden == true ? .on : .off; alpha.stringValue = n.alpha.map { "\($0)" } ?? ""
        if let d = model.draft, d.nodeID == id { switch d.value { case .hidden(let b): hidden.state = b ? .on : .off; case .alpha(let a): alpha.stringValue = "\(a)" } }
    }
    private func choose(_ id: String?) {
        if model.pending != nil && id != model.selection && id.flatMap({ model.snapshot?.kind($0) }) != .swiftUI {
            revoke(); model.invalidate(); status.stringValue = "선택 변경으로 작업 권한이 해제되었습니다. 새 캡처 필요"
        }
        model.select(id); renderDetail()
        if let s = model.snapshot {
            status.stringValue = "\(s.nodes.count)개 뷰 · \(model.selection.map { "선택: \(s.title($0))" } ?? "선택 없음")\(model.stale ? " · 오래됨 / 읽기 전용" : "")"
        }
    }
    private func reveal(_ id: String) {
        guard model.snapshot?.kind(id) != nil else { return }
        func expand(_ nodeID: String) { guard let p = model.snapshot?.parent(nodeID) else { return }; expand(p); tree.expandItem(p as NSString) }
        let prev = updatingTreeSelection; updatingTreeSelection = true; defer { updatingTreeSelection = prev }
        expand(id); let row = tree.row(forItem: id as NSString)
        if row >= 0 { tree.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false); tree.scrollRowToVisible(row) }
    }
    private func selectAndReveal(_ id: String) { choose(id); reveal(id) }
    private func pick(_ p: SIMD2<Float>) {
        let ids = renderer?.candidates(at: p) ?? []
        resetCandidates(ids.isEmpty ? "선택 후보 없음" : "겹친 뷰 \(ids.count)개 — 선택", ids: ids)
        for id in ids { let n = model.snapshot?.nodes[id]; candidates.addItem(withTitle: "\(n?.className ?? "") \(n?.label ?? "") · \(id)") }
        if ids.count == 1 { selectAndReveal(ids[0]) }
    }
    @objc private func chooseCandidate() { let i = candidates.indexOfSelectedItem - 1; if candidateIDs.indices.contains(i) { selectAndReveal(candidateIDs[i]) } }
    private func children(_ item: Any?) -> [String] {
        ((item as? String).flatMap { model.snapshot?.children($0) } ?? model.snapshot?.roots ?? []).filter { visible.contains($0) }
    }
    func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
    func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] as NSString }
    func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(item).isEmpty }
    func outlineView(_ ov: NSOutlineView, viewFor col: NSTableColumn?, item: Any) -> NSView? {
        guard let id = item as? String, let s = model.snapshot, s.kind(id) != nil else { return nil }
        return NSTextField(labelWithString: s.title(id))
    }
    func outlineViewSelectionDidChange(_ n: Notification) { if !updatingTreeSelection { choose(tree.item(atRow: tree.selectedRow) as? String) } }
    func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSSearchField === search {
            reloadTree(); status.stringValue = visible.isEmpty ? "검색 결과 없음" : "검색 결과 · 선택하려면 행을 누르세요."
        } else if obj.object as? NSTextField === alpha, let id = model.selection, model.canEdit("alpha"), let a = Double(alpha.stringValue) {
            model.draft = (id, .alpha(a))
        }
    }
    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if c === search, sel == #selector(NSResponder.moveDown(_:)) { window?.makeFirstResponder(tree); return true }; return false
    }
    override func cancelOperation(_ sender: Any?) {
        if !candidateIDs.isEmpty { candidateIDs = []; candidates.removeAllItems(); return }
        if model.draft != nil { model.draft = nil; renderDetail(); return }
        if model.loading || model.pending != nil { cancelNow(); return }; close()
    }
    @objc private func draftHidden() { if let id = model.selection { model.draft = (id, .hidden(hidden.state == .on)) } }
    @objc private func editHidden() { draftHidden(); applyDraft() }
    @objc private func editAlpha() {
        guard let id = model.selection, model.canEdit("alpha"), let a = Double(alpha.stringValue), a.isFinite, (0...1).contains(a) else {
            result.stringValue = "alpha는 0…1의 유한값이어야 합니다."; return
        }
        model.draft = (id, .alpha(a)); applyDraft()
    }
    private func runMutation(_ text: String, _ call: (@escaping (Result<[String: Any], Error>) -> Void) -> Void) {
        guard let node = model.selection else { return }
        let g = model.generation; result.stringValue = text; updateGates()
        call { [weak self] in self?.finish($0, generation: g, node: node) }
    }
    private func applyDraft() { guard let cmd = model.beginEdit() else { return }; runMutation("적용 중…") { callbacks.edit(model.context, cmd, $0) } }
    @objc private func revertNow() {
        guard let tok = model.receipt?.undoToken, let s = model.snapshot, let e = s.editing, let op = model.beginRevert() else { return }
        let wire: [String: Any] = ["operationID": op.uuidString, "captureID": s.captureID, "inspectionID": e.inspectionID, "ownerID": e.ownerID, "targetEpoch": e.targetEpoch, "undoToken": tok]
        runMutation("복원 중…") { callbacks.revert(model.context, wire, $0) }
    }
    private func finish(_ res: Result<[String: Any], Error>, generation g: UInt64, node: String) {
        guard isCurrent(g) else { return }
        do {
            let r = try InspectorReceipt(res.get()); guard model.complete(r, generation: g, nodeID: node) else { return }
            result.stringValue = "대상: \(node)\n상태: \(r.status)\n변경: \(r.outcome)\n관측: \(r.observed.text)\n\(cleanupSummary(r.cleanup))\(r.needsRefresh ? "\n새 캡처 필요" : "")"
        } catch { model.failOperation(generation: g); result.stringValue = "결과 불확실 · 재실행 전 새 캡처 필요: \(error.localizedDescription)" }
        updateGates()
    }
    private func cleanupSummary(_ v: InspectorValue) -> String {
        guard case .object(let c) = v else { return "정리 상태 미확인" }
        let ok: (Bool) -> String = { $0 ? "확인" : "미확인" }
        let rec = if case .object(let r) = c["recovery"] { r["verified"] == .bool(true) } else { false }
        return "debugger 분리: \(ok(c["detach"] == .string("success")))\n앱 복구: \(ok(rec))\n자식 프로세스 종료: \(ok(c["childrenReaped"] == .bool(true)))"
    }
    private func orbit(_ x: Float, _ y: Float) { renderer?.camera.yaw += x; renderer?.camera.pitch = max(-1.4, min(1.4, (renderer?.camera.pitch ?? 0) + y)); scene.needsDisplay = true }
    private func zoom(_ d: Float) { renderer?.camera.zoom = max(0.1, min(8, (renderer?.camera.zoom ?? 1) + d)); scene.needsDisplay = true }
    @objc private func orbitStep(_ b: NSButton) { let s = Self.orbitSteps[b.tag]; orbit(s.1, s.2) }
    @objc private func zoomStep(_ b: NSButton) { zoom(Self.zoomSteps[b.tag].1) }
    @objc private func resetCamera() { renderer?.camera = InspectorCamera(); depth.doubleValue = 12; scene.needsDisplay = true }
    @objc private func changeDepth() { renderer?.camera.explosion = depth.floatValue; scene.needsDisplay = true }
    func windowWillClose(_ n: Notification) {
        closed = true; revoke(); model.invalidate(); renderer?.releaseCapture(); timer?.invalidate(); timer = nil
        scene.onPick = { _ in }; scene.onOrbit = { _, _ in }; scene.onZoom = { _ in }; callbacks.restoreHostFocus(); callbacks = .noop
    }
}
