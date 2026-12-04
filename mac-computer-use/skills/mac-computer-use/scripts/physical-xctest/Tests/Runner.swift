import CryptoKit
import Darwin
import XCTest

private struct Request: Decodable {
    let session: UUID, sequence: Int, action: String, target: String?, seconds: Double?
    var text: String? = nil, label: String? = nil
}
private struct RunnerError: LocalizedError { let errorDescription: String?; init(_ m: String) { errorDescription = m } }
private func check(_ ok: Bool, _ msg: String) throws { if !ok { throw RunnerError(msg) } }

final class MacPilotTests: XCTestCase {
    private let issueLock = NSLock()
    private var issueCount = 0
    override func record(_ issue: XCTIssue) { issueLock.withLock { issueCount += 1 }; super.record(issue) }

    func testServe() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let session = UUID(uuidString: env["MACPILOT_SESSION"] ?? ""),
              let secret = Data(base64Encoded: env["MACPILOT_KEY"] ?? ""), secret.count == 32 else {
            throw RunnerError("Start this runner from MacPilot.")
        }
        let key = SymmetricKey(data: secret), target = env["MACPILOT_TARGET"]
        #if os(watchOS)
        let files = true
        #else
        // A network-connected iPhone or iPad has no USB loopback; it uses the same file exchange as the watch.
        let files = env["MACPILOT_TRANSPORT"] == "files"
        #endif
        if files {
            let fm = FileManager.default
            let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("macpilot-\(session.uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: dir) }
            func path(_ n: String) -> URL { dir.appendingPathComponent(n) }
            try await serve(session: session, target: target, receive: { seq, deadline in
                let req = path("request-\(seq)")
                while XCTestSocket.now < deadline {
                    if fm.fileExists(atPath: req.path) {
                        let h = try FileHandle(forReadingFrom: req)
                        let bytes: Data = try { defer { try? h.close() }; return try h.read(upToCount: XCTestSocket.Direction.request.limit + 5) ?? Data() }()
                        if let data = try XCTestSocket.open(bytes, as: .request, key: key) {
                            if seq > 1 { try fm.removeItem(at: path("request-\(seq - 1)")) }
                            return data
                        }
                    }
                    try await Task.sleep(nanoseconds: 150_000_000)
                }
                throw XCTestSocketError.timeout
            }, reply: { seq, data in
                try XCTestSocket.frame(data, as: .reply, key: key).write(to: path("reply-\(seq)"), options: .atomic)
                if seq > 0 { try fm.removeItem(at: path("reply-\(seq - 1)")) }
            })
            return
        }
        #if !os(watchOS)
        guard let port = UInt16(env["MACPILOT_PORT"] ?? ""), port >= 49152 else { throw RunnerError("Invalid USB port.") }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        try check(listener >= 0, "Cannot create the runner socket."); defer { close(listener) }
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                               sin_port: port.bigEndian, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")),
                               sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try check(bound == 0 && listen(listener, 1) == 0, "Cannot listen on the runner loopback port.")
        try XCTestSocket.wait(listener, events: Int16(POLLIN), until: XCTestSocket.now + 90)
        let fd = accept(listener, nil, nil)
        try check(fd >= 0, "Cannot accept the USB connection."); defer { close(fd) }
        var one: Int32 = 1
        try check(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
                  "Cannot configure the USB connection.")
        try await serve(XCTestSocket(fd: fd, key: key), session: session, target: target)
        #endif
    }

    private func serve(_ socket: XCTestSocket, session: UUID, target: String?) async throws {
        try await serve(session: session, target: target,
                        receive: { try socket.receive(.request, until: $1) },
                        reply: { try socket.send($1, as: .reply, until: XCTestSocket.now + 5) })
    }
    private func serve(session: UUID, target: String?, receive: (Int, Double) async throws -> Data,
                       reply: (Int, Data) throws -> Void) async throws {
        func send(_ seq: Int, _ payload: [String: Any]) throws {
            let rec = payload.merging(["session": session.uuidString, "sequence": seq]) { _, new in new }
            try reply(seq, JSONSerialization.data(withJSONObject: rec))
        }
        try send(0, ["state": "ready"])
        var seq = 1; let expiry = XCTestSocket.now + 900
        while XCTestSocket.now < expiry {
            let data: Data
            do { data = try await receive(seq, min(expiry, XCTestSocket.now + 120)) }
            catch XCTestSocketError.closed, XCTestSocketError.timeout { return }
            let req = try JSONDecoder().decode(Request.self, from: data)
            try check(req.session == session && req.sequence == seq, "Unexpected XCTest session or sequence.")
            if req.action == "stop" { return }
            let result: [String: Any]
            do {
                let count = issueLock.withLock { issueCount }
                let value = try await execute(req, bundleID: target)
                try check(issueLock.withLock { issueCount == count }, "XCTest reported an interaction failure. Observe the app before retrying.")
                result = value
            } catch { result = ["error": error.localizedDescription] }
            try send(seq, result); seq += 1
        }
    }

    @MainActor
    private func execute(_ request: Request, bundleID: String?) async throws -> [String: Any] {
        if request.action == "ping" { return ["state": "pong"] }
        guard let bundleID, !bundleID.isEmpty else { throw RunnerError("This session has no target application.") }
        let app = XCUIApplication(bundleIdentifier: bundleID)
        func requireForeground() throws { try check(app.state == .runningForeground, "The selected app must already be in the foreground.") }
        if request.action == "activate" { app.activate(); try requireForeground(); return ["state": "foreground"] }
        try requireForeground()
        if request.action == "describe" {
            var rows: [[String: Any]] = [], truncated = false
            func visit(_ item: XCUIElementSnapshot, depth: Int) {
                guard rows.count < 200, depth <= 32 else { truncated = true; return }
                var row: [String: Any] = ["depth": depth, "type": item.elementType.rawValue,
                                          "identifier": String(item.identifier.prefix(256)),
                                          "label": String(item.label.prefix(256)), "enabled": item.isEnabled]
                if let v = item.value as? String, item.elementType == .staticText || !v.isEmpty { row["value"] = String(v.prefix(256)) }
                rows.append(row)
                for child in item.children { if rows.count >= 200 { truncated = true; break }; visit(child, depth: depth + 1) }
            }
            visit(try app.snapshot(), depth: 0); try requireForeground()
            return ["elements": rows, "truncated": truncated]
        }
        guard ["wait", "tap", "type"].contains(request.action),
              (request.target == nil) != (request.label == nil), let val = request.target ?? request.label,
              !val.isEmpty, val.utf8.count <= 256 else { throw RunnerError("Pass one exact accessibility identifier or label.") }
        let matches = app.descendants(matching: .any).matching(NSPredicate(format: "%K == %@", request.target == nil ? "label" : "identifier", val))
        if request.action == "wait" {
            let seconds = request.seconds ?? 3
            try check(seconds.isFinite && (0...10).contains(seconds), "Wait must be 0 to 10 seconds.")
            let deadline = XCTestSocket.now + seconds
            while true {
                try requireForeground()
                if matches.count > 0 { return ["found": true] }
                if XCTestSocket.now >= deadline { return ["found": false] }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        try check(matches.count == 1, "Input requires exactly one matching element.")
        let el = matches.element
        try check(el.isHittable && el.isEnabled, "The element cannot receive a tap.")
        try requireForeground()
        if request.action == "type" {
            guard [.textField, .textView, .searchField].contains(el.elementType),
                  let text = request.text, !text.isEmpty, text.count <= 200, text.utf8.count <= 2048 else {
                throw RunnerError("Typing requires a plain text field and 1 to 200 characters (up to 2048 bytes).")
            }
            el.tap(); try requireForeground(); el.typeText(text)
            return ["state": "text dispatched"]
        }
        el.tap()
        return ["state": "tap dispatched"]
    }
}
