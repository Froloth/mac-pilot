import AppKit

final class DecisionSettingsWindow: NSObject, NSWindowDelegate {
    static let shared = DecisionSettingsWindow()
    var sessionEnvironment: () -> [String: String] = { [:] }
    private let defaults: UserDefaults, readKey: () throws -> String, writeKey: (String) throws -> Void, transport: DecisionTransport
    private var window: NSWindow?, task: URLSessionDataTask?, generation = 0
    private let model = NSTextField(), key = NSSecureTextField()
    private let deleteKey = NSButton(checkboxWithTitle: "저장된 OpenAI 키 삭제", target: nil, action: nil)
    private let source = NSTextField(wrappingLabelWithString: ""), status = NSTextField(wrappingLabelWithString: "연결 확인 전")
    private let requestText = NSTextView(), resultText = NSTextView()
    private var probeButton: NSButton!, cancelProbeButton: NSButton!

    init(defaults: UserDefaults = .standard, readKey: @escaping () throws -> String = DecisionSettings.key,
         writeKey: @escaping (String) throws -> Void = DecisionSettings.storeKey, transport: DecisionTransport = .shared) {
        self.defaults = defaults; self.readKey = readKey; self.writeKey = writeKey; self.transport = transport
        super.init()
    }
    func show() {
        precondition(Thread.isMainThread)
        if window == nil { build() }
        if window?.isVisible != true { load(); window?.center() }
        window?.makeFirstResponder(model); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private func setProbing(_ active: Bool) { probeButton?.isEnabled = !active; cancelProbeButton?.isEnabled = active }
    private func setReport(status s: String, req: String? = nil, res: String) {
        status.stringValue = s; if let req { requestText.string = req }; resultText.string = res
    }
    private func build() {
        let h = max(560, min(820, (NSScreen.main?.visibleFrame.height ?? 920) - 80))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: h),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "OpenAI Decisions 설정"; w.delegate = self; w.isReleasedWhenClosed = false; w.minSize = NSSize(width: 600, height: 500)
        status.setAccessibilityLabel("연결 확인 상태")
        let info = NSTextField(wrappingLabelWithString: "메뉴바 설정은 데몬 환경을 사용합니다. 키 우선순위는 Keychain → 현재 MCP 세션 → 데몬 환경이며, 저장 모델은 환경보다 우선합니다. 연결 확인은 저장된 설정으로 합성 텍스트만 전송합니다. 요청·결과에는 API 키와 인증 헤더를 표시하지 않습니다.")
        info.textColor = .secondaryLabelColor; info.font = .systemFont(ofSize: 12)
        func row(_ title: String, _ field: NSTextField, access: String, placeholder: String) -> NSStackView {
            field.setAccessibilityLabel(access); field.placeholderString = placeholder; field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let label = NSTextField(labelWithString: title); label.widthAnchor.constraint(equalToConstant: 100).isActive = true
            let s = NSStackView(views: [label, field]); s.alignment = .centerY; s.spacing = 8; return s
        }
        func makeScroll(_ doc: NSView, border: NSBorderType = .noBorder, height: CGFloat? = nil) -> NSScrollView {
            let s = NSScrollView(); s.hasVerticalScroller = true; s.autohidesScrollers = border == .noBorder; s.borderType = border; s.documentView = doc
            if let height { s.heightAnchor.constraint(equalToConstant: height).isActive = true }
            return s
        }
        func report(_ title: String, _ text: NSTextView, placeholder: String, height: CGFloat) -> [NSView] {
            let label = NSTextField(labelWithString: title); label.font = .boldSystemFont(ofSize: 12)
            text.string = placeholder; text.isEditable = false; text.isSelectable = true
            text.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular); text.textContainerInset = NSSize(width: 10, height: 8)
            text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true; text.setAccessibilityLabel(title)
            return [label, makeScroll(text, border: .bezelBorder, height: height)]
        }
        func btn(_ title: String, _ action: Selector) -> NSButton { NSButton(title: title, target: self, action: action) }
        probeButton = btn("저장된 설정 연결 확인", #selector(probe)); cancelProbeButton = btn("확인 취소", #selector(cancelProbe))
        cancelProbeButton.isEnabled = false
        let buttons = NSStackView(views: [probeButton, cancelProbeButton, btn("취소", #selector(cancel)), btn("저장", #selector(save))])
        buttons.spacing = 8
        let views: [NSView] = [
            row("모델", model, access: "Decisions 모델", placeholder: "gpt-6-luna"),
            row("OpenAI API 키", key, access: "새 OpenAI API 키 · 비워두면 기존 키 유지", placeholder: "새 키 입력 (비워두면 기존 키 유지)"),
            deleteKey, info, source, buttons, status,
        ] + report("연결 확인 요청", requestText, placeholder: "연결 확인을 누르면 실제 전송할 요청을 표시합니다.", height: 170)
          + report("연결 확인 결과 · 검증된 응답", resultText, placeholder: "아직 연결 확인 결과가 없습니다.", height: 180)
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        let doc = DecisionSettingsDocumentView(); doc.addSubview(stack); let scroll = makeScroll(doc)
        [stack, doc, scroll].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        w.contentView!.addSubview(scroll)
        func pin(_ a: NSView, to b: NSView, dx: CGFloat = 0, dy: CGFloat = 0) -> [NSLayoutConstraint] {
            [a.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: dx), a.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: -dx),
             a.topAnchor.constraint(equalTo: b.topAnchor, constant: dy), a.bottomAnchor.constraint(equalTo: b.bottomAnchor, constant: -dy)]
        }
        NSLayoutConstraint.activate(pin(scroll, to: w.contentView!) + pin(stack, to: doc, dx: 20, dy: 18)
            + [doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)]
            + views.filter { $0 !== deleteKey && $0 !== buttons }.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        window = w
    }
    private func load() {
        do {
            let c = try DecisionSettings.resolve(session: sessionEnvironment(), defaults: defaults, readKey: readKey)
            model.stringValue = c.model; key.stringValue = ""; deleteKey.state = .off
            source.stringValue = "설정 출처: \(c.source)\n키 출처: \(c.keySource)"
        } catch { source.stringValue = "설정 출처 확인 실패"; status.stringValue = error.localizedDescription }
    }
    @objc private func save() {
        do {
            var c = DecisionConfiguration()
            let trimmed = model.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            c.model = trimmed.isEmpty ? "gpt-6-luna" : trimmed; try DecisionCodec.validate(c)
            if deleteKey.state == .on && !key.stringValue.isEmpty { throw DecisionServiceError("키 입력과 삭제를 동시에 선택할 수 없습니다.") }
            if deleteKey.state == .on { try writeKey("") } else if !key.stringValue.isEmpty { try writeKey(key.stringValue) }
            defaults.set(["model": c.model], forKey: DecisionSettings.settingKey); cancelProbe(); load()
            setReport(status: "저장됨 · 연결 확인 전", req: "저장된 설정으로 연결 확인을 실행하세요.", res: "설정이 변경되었습니다. 아직 연결 확인하지 않았습니다.")
        } catch { status.stringValue = error.localizedDescription }
    }
    @objc private func probe() {
        cancelProbe(); setReport(status: status.stringValue, req: "요청 준비 중…", res: "응답 대기 중…")
        var secret = ""; let start = DispatchTime.now().uptimeNanoseconds
        do {
            let c = try DecisionSettings.resolve(session: sessionEnvironment(), defaults: defaults, readKey: readKey); secret = c.apiKey
            let req = try DecisionCodec.request(DecisionCodec.probe, config: c, timeout: 15)
            requestText.string = DecisionProbeDisplay.request(req, redacting: secret)
            let token = generation; status.stringValue = "연결 확인 중…"; setProbing(true)
            task = try transport.send(DecisionCodec.probe, config: c, timeout: 15) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    self.task = nil; self.setProbing(false)
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
                    defer { NSAccessibility.post(element: self.status, notification: .valueChanged) }
                    switch result {
                    case .success(let answer):
                        let ok = answer["connection"]?["type"] as? String == "predicate"
                        self.setReport(status: ok ? "연결 확인 성공" : "연결 실패: 테스트 요청이 거부되었습니다.",
                                       res: DecisionProbeDisplay.result(answer, elapsed: elapsed, redacting: c.apiKey))
                    case .failure(let error):
                        let msg = DecisionProbeDisplay.failure(error, redacting: c.apiKey)
                        self.setReport(status: "연결 실패: " + msg, res: "소요 시간: \(String(format: "%.2f", elapsed))초\n\n" + msg)
                    }
                }
            }
        } catch {
            setProbing(false); let msg = DecisionProbeDisplay.failure(error, redacting: secret)
            setReport(status: "연결 실패: " + msg, req: "전송하지 않았습니다. 저장된 설정과 API 키를 확인하세요.", res: msg)
        }
    }
    @objc private func cancelProbe() {
        generation += 1; let running = task != nil; task?.cancel(); task = nil; setProbing(false)
        if running { setReport(status: "연결 확인 취소됨", res: "사용자가 연결 확인을 취소했습니다. 이 요청의 늦은 응답은 표시하지 않습니다.") }
    }
    @objc private func cancel() { window?.close() }
    func windowWillClose(_ notification: Notification) { cancelProbe(); key.stringValue = "" }
}

enum DecisionProbeDisplay {
    private static func redact(_ text: String, secret: String) -> String { secret.isEmpty ? text : text.replacingOccurrences(of: secret, with: "[REDACTED]") }
    private static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "JSON 표시 실패"
    }
    static func request(_ req: URLRequest, redacting secret: String) -> String {
        let body = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) }
        return redact("\(req.httpMethod ?? "POST") \(req.url?.absoluteString ?? "")\n\n" + (body.map(json) ?? "본문 없음"), secret: secret)
    }
    static func result(_ answers: [String: [String: Any]], elapsed: TimeInterval, redacting secret: String) -> String {
        redact("소요 시간: \(String(format: "%.2f", elapsed))초\n\n" + json(answers), secret: secret)
    }
    static func failure(_ error: Error, redacting secret: String) -> String {
        redact((error as? DecisionServiceError)?.message ?? "판단 요청을 완료하지 못했습니다.", secret: secret)
    }
}

private final class DecisionSettingsDocumentView: NSView { override var isFlipped: Bool { true } }
