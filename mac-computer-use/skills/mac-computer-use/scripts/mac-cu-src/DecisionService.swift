import Foundation
import Security

struct DecisionServiceError: LocalizedError {
    let message: String; init(_ message: String) { self.message = message }; var errorDescription: String? { message }
}
private func err(_ message: String) -> DecisionServiceError { DecisionServiceError(message) }
struct DecisionConfiguration { var model = "gpt-6-luna", apiKey = "", source = "기본 설정", keySource = "키 없음" }

enum DecisionSettings {
    static var keychainService: String { (Bundle.main.bundleIdentifier ?? "com.kakao.mac-cu") + ".decisions" }
    static let settingKey = "decisionConfiguration.v1"
    static let environmentNames = ["MAC_CU_DECISION_MODEL", "OPENAI_API_KEY", "MAC_CU_WEBINSPECTOR_DEBUG"]
    private static func secQuery(_ extra: [CFString: Any] = [:]) -> CFDictionary {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: "openai"]
        extra.forEach { q[$0.key as String] = $0.value }
        return q as CFDictionary
    }
    static func key() throws -> String {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(secQuery([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseAuthenticationUI: kSecUseAuthenticationUIFail]), &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw err("Keychain 키를 읽을 수 없습니다 (\(status)). 설정에서 키 접근을 확인하세요.")
        }
        return value
    }
    static func storeKey(_ value: String) throws {
        if value.isEmpty {
            let s = SecItemDelete(secQuery())
            guard s == errSecSuccess || s == errSecItemNotFound else { throw err("Keychain 삭제 실패 (\(s)).") }; return
        }
        let data = Data(value.utf8)
        var s = SecItemUpdate(secQuery(), [kSecValueData as String: data] as CFDictionary)
        if s == errSecItemNotFound { s = SecItemAdd(secQuery([kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]), nil) }
        guard s == errSecSuccess else { throw err("Keychain 저장 실패 (\(s)).") }
    }
    static func resolve(session: [String: String] = [:], environment: [String: String] = ProcessInfo.processInfo.environment,
                        defaults: UserDefaults = .standard, readKey: () throws -> String = key) throws -> DecisionConfiguration {
        var c = DecisionConfiguration()
        let first: ([(String?, String)]) -> (String, String)? = { $0.compactMap { v, s in v.flatMap { $0.isEmpty ? nil : ($0, s) } }.first }
        let envModel = session["MAC_CU_DECISION_MODEL"] ?? environment["MAC_CU_DECISION_MODEL"]
        let envSrc = session["MAC_CU_DECISION_MODEL"] != nil ? "MCP 세션 환경" : "데몬 환경"
        if let (m, s) = first([(defaults.dictionary(forKey: settingKey)?["model"] as? String, "메뉴바 저장 설정 (환경 모델보다 우선)"), (envModel, envSrc)]) {
            (c.model, c.source) = (m, s)
        }
        if let (k, s) = first([(try readKey(), "이 앱의 Keychain"),
                               (session["OPENAI_API_KEY"], "현재 MCP 세션 OPENAI_API_KEY (메모리 전용)"),
                               (environment["OPENAI_API_KEY"], "데몬 OPENAI_API_KEY (메모리 전용)")]) {
            (c.apiKey, c.keySource) = (k, s)
        }
        return c
    }
}

enum DecisionCodec {
    private static let dataImages: Set<String> = ["data:image/png", "data:image/jpeg", "data:image/webp", "data:image/gif"]
    static let probe: [String: Any] = ["input": "Synthetic connection test: the word is READY.",
                                       "questions": ["connection": ["type": "predicate", "instructions": "Does the synthetic text contain READY?"]]]
    static func validate(_ config: DecisionConfiguration) throws {
        guard config.model == "gpt-6-luna" else { throw err("OpenAI Decisions는 gpt-6-luna 모델만 지원합니다.") }
    }
    static func finiteNumber(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    static func probability(_ value: Any?) throws -> Double {
        guard let d = finiteNumber(value), (0...1).contains(d) else { throw err("응답 확률/confidence가 0…1 범위의 유한수가 아닙니다.") }
        return d
    }
    static func parts(_ value: Any) throws -> Any {
        if let text = value as? String { return text }
        guard let items = value as? [[String: Any]], !items.isEmpty else { throw err("지원하지 않는 판단 입력 형식입니다.") }
        return try items.map { part -> [String: Any] in
            switch part["type"] as? String {
            case "input_text":
                guard let text = part["text"] as? String else { throw err("텍스트 입력이 잘못되었습니다.") }
                return ["type": "input_text", "text": text]
            case "input_image":
                guard let url = part["image_url"] as? String else { throw err("이미지 URL이 없습니다.") }
                if url.hasPrefix("data:") {
                    guard let s = url.range(of: ";base64,"), dataImages.contains(String(url[..<s.lowerBound])),
                          let raw = Data(base64Encoded: String(url[s.upperBound...])), !raw.isEmpty else { throw err("잘못된 이미지 data URL입니다.") }
                } else {
                    guard let u = URL(string: url), u.scheme == "https", u.host != nil, u.user == nil, u.password == nil else {
                        throw err("이미지는 base64 data URL 또는 공개 HTTPS URL이어야 합니다.")
                    }
                }
                return ["type": "input_image", "image_url": url]
            default: throw err("지원하지 않는 입력 파트입니다.")
            }
        }
    }
    static func input(_ state: Any) throws -> Any {
        if let text = state as? String { return text }
        guard let messages = state as? [[String: Any]], !messages.isEmpty else { throw err("판단할 텍스트/이미지 입력이 없습니다.") }
        return try messages.map { msg -> [String: Any] in
            guard let role = msg["role"] as? String, ["user", "system", "developer"].contains(role),
                  let content = msg["content"] else { throw err("지원하지 않는 입력 메시지 역할 또는 내용입니다.") }
            return ["role": role, "content": try parts(content)]
        }
    }
    static func question(_ id: String, _ value: Any) throws -> [String: Any] {
        guard !id.isEmpty, let q = value as? [String: Any], let type = q["type"] as? String else { throw err("질문 id/type이 잘못되었습니다.") }
        guard let instructions = q["instructions"] else { throw err("질문 instructions가 필요합니다.") }
        var result: [String: Any] = ["name": id, "type": type, "instructions": try parts(instructions)]
        switch type {
        case "predicate": break
        case "choice", "score":
            let (key, name, range) = type == "choice" ? ("choices", "value", 2...255) : ("levels", "label", 2...10)
            guard let entries = q[key] as? [[String: String]], range.contains(entries.count),
                  entries.allSatisfy({ !($0[name] ?? "").isEmpty && !($0["description"] ?? "").isEmpty }),
                  Set(entries.compactMap { $0[name] }).count == entries.count else { throw err("질문의 선택지 또는 점수 수준이 잘못되었습니다.") }
            result[key] = entries
        default: throw err("지원하지 않는 질문 type입니다.")
        }
        return result
    }
    static func request(_ body: [String: Any], config: DecisionConfiguration, timeout: TimeInterval = 60) throws -> URLRequest {
        try validate(config)
        guard let questions = body["questions"] as? [String: Any], (1...400).contains(questions.count),
              let state = body["input"] else { throw err("판단 입력과 질문 1…400개가 필요합니다.") }
        guard !config.apiKey.isEmpty else { throw err("OpenAI API 키가 없습니다. 메뉴바 설정에서 Keychain에 저장하거나 MCP 환경 키를 설정하세요.") }
        if let o = body["model"] as? String, !o.isEmpty, o != config.model { throw err("요청 모델은 gpt-6-luna여야 합니다.") }
        let payload: [String: Any] = ["model": config.model, "input": try input(state),
                                      "questions": try questions.keys.sorted().map { try question($0, questions[$0]!) }]
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/decisions")!, timeoutInterval: timeout)
        req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer " + config.apiKey, forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return req
    }
    static func decode(_ data: Data, questions: [String: Any], config: DecisionConfiguration) throws -> [String: [String: Any]] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw err("판단 응답은 JSON 객체여야 합니다.") }
        guard obj["model"] as? String == config.model, let answers = obj["answers"] as? [[String: Any]],
              answers.count == questions.count else { throw err("OpenAI 응답 모델 또는 질문 수가 다릅니다.") }
        var result: [String: [String: Any]] = [:]
        for (name, answer) in zip(questions.keys.sorted(), answers) {
            guard answer["name"] as? String == name, let q = questions[name], let type = answer["type"] as? String else {
                throw err("응답 질문 name이 누락·중복되었거나 예상 밖입니다.")
            }
            let expected = try question(name, q)
            if type == "refusal" { result[name] = ["type": "unknown"]; continue }
            guard type == expected["type"] as? String else { throw err("응답 질문 type이 다릅니다.") }
            if type == "predicate" { result[name] = ["type": "predicate", "probability": try probability(answer["probability"])]; continue }
            let confidence = try probability(answer["confidence"]), isChoice = type == "choice"
            guard let probs = answer["probabilities"] as? [[String: Any]] else { throw err("확률 배열이 없습니다.") }
            let labels = isChoice ? [] : (expected["levels"] as! [[String: String]]).map { $0["label"]! }
            let options = isChoice ? (expected["choices"] as! [[String: String]]).map { $0["value"]! } : labels.indices.map(String.init)
            guard probs.count == options.count else { throw err("확률 선택지가 누락되었습니다.") }
            let dist = try Dictionary(probs.map { entry -> (String, Double) in
                let key: String
                if isChoice {
                    guard let v = entry["value"] as? String else { throw err("선택 value의 자료형이 다릅니다.") }; key = v
                } else {
                    guard let d = finiteNumber(entry["value"]), d >= 0, d < Double(options.count), d == floor(d),
                          entry["label"] as? String == labels[Int(d)] else { throw err("점수 value/label이 다릅니다.") }
                    key = String(Int(d))
                }
                guard options.contains(key) else { throw err("확률 선택 value가 중복되었거나 예상 밖입니다.") }
                return (key, try probability(entry["probability"]))
            }, uniquingKeysWith: { _, _ in throw err("확률 선택 value가 중복되었거나 예상 밖입니다.") })
            guard abs(dist.values.reduce(0, +) - 1) < 0.001 else { throw err("확률 합계가 1이 아닙니다.") }
            var out: [String: Any] = ["type": type, "confidence": confidence, "probabilities": dist]
            if isChoice {
                guard let choice = answer["choice"] as? String, let p = dist[choice], p + 0.001 >= (dist.values.max() ?? 0) else {
                    throw err("선택 응답 value와 확률 분포가 다릅니다.")
                }
                out["choice"] = choice
            } else {
                let mean = options.enumerated().reduce(0.0) { $0 + Double($1.offset) * dist[$1.element]! }
                guard let score = finiteNumber(answer["score"]), (0...Double(options.count - 1)).contains(score), abs(score - mean) < 0.001 else {
                    throw err("점수와 확률 분포가 일치하지 않습니다.")
                }
                out["score"] = score
            }
            result[name] = out
        }
        return result
    }
}

final class DecisionRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                    newRequest req: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum DecisionPendingRequests {
    private static let lock = NSLock()
    private static var cancellations: [UUID: () -> Void] = [:], cleanupIDs: Set<UUID> = [], generation: UInt64 = 0
    static var inputState: (pending: Bool, generation: UInt64) { lock.withLock { (!cleanupIDs.isEmpty, generation) } }
    static func register(_ cancel: @escaping () -> Void) -> UUID { lock.withLock { let id = UUID(); cancellations[id] = cancel; return id } }
    static func remove(_ id: UUID) { lock.withLock { _ = cancellations.removeValue(forKey: id) } }
    private static func cancelAll(adding cleanupID: UUID? = nil) {
        lock.withLock { if let cleanupID { cleanupIDs.insert(cleanupID) }; generation &+= 1; return Array(cancellations.values) }.forEach { $0() }
    }
    static func cancelForInputCleanup() { cancelAll() }
    static func beginInputCleanup() -> () -> Void {
        let id = UUID(); cancelAll(adding: id); return { lock.withLock { _ = cleanupIDs.remove(id) } }
    }
}

final class DecisionReplyLatch {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Result<[String: [String: Any]], Error>?
    func finish(_ result: Result<[String: [String: Any]], Error>) {
        if lock.withLock({ guard value == nil else { return false }; value = result; return true }) { ready.signal() }
    }
    func get() throws -> [String: [String: Any]] {
        guard let r = lock.withLock({ value }) else { throw err("판단 응답이 없습니다.") }; return try r.get()
    }
}

final class DecisionTransport {
    static let shared = DecisionTransport()
    let session: URLSession
    init(session: URLSession? = nil) {
        self.session = session ?? URLSession(configuration: .ephemeral, delegate: DecisionRedirectGuard(), delegateQueue: nil)
    }
    func sendWaiting(_ body: [String: Any], config: DecisionConfiguration, timeout: TimeInterval = 60,
                     isCancelled: () -> Bool = { false }) throws -> [String: [String: Any]] {
        let state = DecisionPendingRequests.inputState
        guard !isCancelled(), !state.pending else { throw err("입력 해제 중이거나 판단이 취소되었습니다.") }
        let deadline = DispatchTime.now() + max(0, timeout), latch = DecisionReplyLatch()
        let task = try send(body, config: config, timeout: timeout) { latch.finish($0) }
        let reg = DecisionPendingRequests.register { task.cancel(); latch.finish(.failure(err("입력 해제를 위해 판단을 취소했습니다."))) }
        defer { DecisionPendingRequests.remove(reg) }
        func cancelled() -> Bool { isCancelled() || DecisionPendingRequests.inputState.generation != state.generation }
        while true {
            if cancelled() { task.cancel(); throw err("판단이 취소되었습니다.") }
            let done = latch.ready.wait(timeout: min(deadline, .now() + .milliseconds(25))) == .success
            if done && cancelled() { task.cancel(); throw err("판단이 취소되었습니다.") }
            if DispatchTime.now() >= deadline { task.cancel(); throw err("판단 전체 제한 시간이 초과되었습니다.") }
            if done { return try latch.get() }
        }
    }
    @discardableResult
    func send(_ body: [String: Any], config: DecisionConfiguration, timeout: TimeInterval = 60,
              completion: @escaping (Result<[String: [String: Any]], Error>) -> Void) throws -> URLSessionDataTask {
        let request = try DecisionCodec.request(body, config: config, timeout: timeout), questions = body["questions"] as! [String: Any]
        let task = session.dataTask(with: request) { data, response, error in
            completion(Result {
                if let e = error as? URLError {
                    throw err(e.code == .cancelled ? "연결 확인/판단이 취소되었습니다."
                        : e.code == .timedOut ? "연결 시간이 초과되었습니다. 잠시 후 다시 시도하세요."
                        : "서버와 통신할 수 없습니다. 네트워크와 주소를 확인하세요 (\(e.code.rawValue)).")
                }
                if error != nil { throw err("판단 서버 통신 오류입니다.") }
                guard let status = (response as? HTTPURLResponse)?.statusCode else { throw err("HTTP 응답을 받지 못했습니다.") }
                guard status == 200 else {
                    let msg = [401: "인증 실패: API 키를 확인하세요.", 403: "접근 거부: 계정·프로젝트 권한과 지원 지역을 확인하세요.",
                               429: "요청 한도 또는 사용량 한도를 초과했습니다."][status]
                        ?? ((500...599).contains(status) ? "서버 오류입니다. 잠시 후 다시 시도하세요."
                            : (300...399).contains(status) ? "서버가 다른 주소로 이동을 요청했습니다. 키 보호를 위해 전송을 중단했습니다."
                            : "요청이 거부되었습니다. 모델과 설정을 확인하세요.")
                    throw err("\(msg) (HTTP \(status))")
                }
                return try DecisionCodec.decode(data ?? Data(), questions: questions, config: config)
            })
        }
        task.resume(); return task
    }
}
