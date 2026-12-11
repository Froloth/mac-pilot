import AppKit
import Foundation

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String) -> String? { self[key] as? String }
    func int(_ key: String) -> Int? {
        guard let n = self[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return self[key] as? Int
    }
    func dbl(_ key: String) -> Double? {
        guard let n = self[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }
    func bool(_ key: String) -> Bool? { self[key] as? Bool }
    func dict(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func dicts(_ key: String) -> [[String: Any]]? { self[key] as? [[String: Any]] }
}

func textResult(_ text: String, isError: Bool = false) -> [String: Any] {
    var out: [String: Any] = ["content": [["type": "text", "text": text]]]
    if isError { out["isError"] = true }
    return out
}

// MARK: - Action effect (structuredContent only; content[].text stays unchanged)

/// Closed vocabulary for what mac-cu itself established about a mutating call.
enum ActionEffect: String { case confirmed, partial, unverifiable, refused }

/// The only follow-ups mac-cu suggests. Each is a read-only observation: no input, foreground, receipt or chain.
enum SafeNextCall {
    case getAppState(app: String, screenshot: Bool)
    /// A read-only list on another MCP server (GestureHub `device`/`physical` with action `list`).
    case gestureHub(tool: String, action: String)
    var json: [String: Any] {
        switch self {
        case let .getAppState(app, shot):
            var arguments: [String: Any] = ["app": app]; if shot { arguments["screenshot"] = true }
            return ["tool": "get_app_state", "arguments": arguments]
        case let .gestureHub(tool, action):
            return ["server": "gesturehub", "tool": tool, "arguments": ["action": action]]
        }
    }
}

/// Merges `effect`, a short `hint` and (refusals only) a read-only `next_call` into structuredContent, keeping its other keys and `isError`.
func withEffect(_ result: [String: Any], _ effect: ActionEffect, hint: String? = nil, next: SafeNextCall? = nil) -> [String: Any] {
    var out = result, info = result.dict("structuredContent") ?? [:]
    info["effect"] = effect.rawValue
    if let hint, !hint.isEmpty { info["hint"] = String(hint.prefix(200)) }
    if effect == .refused, let next { info["next_call"] = next.json }
    out["structuredContent"] = info
    return out
}

func parseJSON(_ data: Data) -> Any? { try? JSONSerialization.jsonObject(with: data) }
func parseJSONDict(_ data: Data) -> [String: Any]? { parseJSON(data) as? [String: Any] }
func encodeJSON(_ value: Any, pretty: Bool = false) -> Data? {
    try? JSONSerialization.data(withJSONObject: value, options: pretty ? [.prettyPrinted, .sortedKeys] : [])
}

func makeLabel(_ text: String = "", size: CGFloat = 12, weight: NSFont.Weight = .regular,
               color: NSColor? = nil, wrap: Bool = false) -> NSTextField {
    let f = wrap ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
    f.font = .systemFont(ofSize: size, weight: weight)
    if let color { f.textColor = color }
    return f
}

/// Works on the first click even while its non-activating panel is not key (permission guide, Tutor Pane).
final class FirstMouseButton: NSButton { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
func makeMenuItem(_ title: String, action: Selector? = nil, target: AnyObject? = nil, key: String = "",
                  rep: Any? = nil, state: NSControl.StateValue = .off, enabled: Bool = true) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.target = target
    item.representedObject = rep
    item.state = state
    item.isEnabled = enabled
    return item
}

// MARK: - Process liveness and agent identity (approval labels, queue ownership, and the menu bar session list)

func processStartTime(of pid: Int32) -> Double? {
    guard pid > 0 else { return nil }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    let tv = info.kp_proc.p_un.__p_starttime
    let value = Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    return value > 0 ? value : nil
}

func isProcessAlive(pid: Int32, start: Double?) -> Bool {
    guard pid > 0 else { return true }
    if kill(pid, 0) != 0 && errno == ESRCH { return false }
    guard let start, let now = processStartTime(of: pid) else { return true }
    return abs(now - start) < 0.5
}

struct AgentIdentity: Equatable {
    var agent, session: String, project = "", thread = "", pid: Int32, processStart: Double? = nil
    var label: String { project.isEmpty ? agent : "\(agent) · \(project)" }
    var json: [String: Any] {
        var o: [String: Any] = ["agent": agent, "session": session, "project": project, "thread": thread, "pid": Int(pid)]
        if let processStart { o["processStart"] = processStart }
        return o
    }
    init(agent: String, session: String, project: String = "", thread: String = "", pid: Int32, processStart: Double? = nil) {
        (self.agent, self.session, self.project, self.thread, self.pid, self.processStart) = (agent, session, project, thread, pid, processStart)
    }
    init?(json: [String: Any]) {
        guard let session = json["session"] as? String, !session.isEmpty, let pid = (json["pid"] as? NSNumber)?.int32Value, pid > 0 else { return nil }
        self.init(agent: json["agent"] as? String ?? "?", session: session, project: json["project"] as? String ?? "",
                  thread: json["thread"] as? String ?? "", pid: pid, processStart: (json["processStart"] as? NSNumber)?.doubleValue)
    }
    static func detect(environment env: [String: String], directory: String, parent: Int32, fallbackAgent: String? = nil) -> AgentIdentity {
        func has(_ prefixes: String...) -> Bool { env.keys.contains { key in prefixes.contains { key.hasPrefix($0) } } }
        func first(_ keys: String...) -> String? { keys.lazy.compactMap { env[$0] }.first { !$0.isEmpty } }

        var detectedAgent: String?
        var session: String?
        if env["CLAUDECODE"] != nil || has("CLAUDE_CODE_") {
            detectedAgent = "Claude Code"
            session = first("CLAUDE_CODE_HOST_SESSION_ID", "CLAUDE_CODE_SESSION_ID")
        } else if has("CODEX_") {
            detectedAgent = "Codex"
            session = first("CODEX_SESSION_ID", "CODEX_THREAD_ID")
        } else if has("ANTIGRAVITY_", "AGY_") {
            detectedAgent = "Antigravity"
            session = first("ANTIGRAVITY_SESSION_ID", "AGY_SESSION_ID")
        }
        if let paseo = first("PASEO_AGENT_ID") {
            detectedAgent = detectedAgent.map { "\($0) via Paseo" } ?? "Paseo"
            session = paseo
        } else if let orca = first("ORCA_AGENT_ID", "ORCA_SESSION_ID") {
            detectedAgent = detectedAgent ?? "Orca"
            session = session ?? orca
        }
        let pid = Int32(env["CLAUDE_PID"] ?? "") ?? parent
        let resolvedDir = first("CLAUDE_PROJECT_DIR", "PASEO_AGENT_CWD", "ORCA_WORKTREE") ?? directory
        return AgentIdentity(agent: detectedAgent ?? fallbackAgent ?? "terminal",
                             session: session ?? "pid \(parent)",
                             project: agentProjectName(resolvedDir),
                             thread: env["T3CODE_THREAD_ID"] ?? "",
                             pid: pid,
                             processStart: processStartTime(of: pid))
    }
}
func agentProjectName(_ directory: String) -> String {
    let start = URL(fileURLWithPath: directory).standardizedFileURL, home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    var url = start
    for _ in 0..<32 where url.path != "/" && url.path != home {
        if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url.lastPathComponent }
        url = url.deletingLastPathComponent()
    }
    return start.path == "/" || start.path == home ? "" : start.lastPathComponent
}
func agentIdentity(hello: [String: Any], agent: String, peer: Int32, parent: (Int32) -> Int32 = parentProcess) -> AgentIdentity {
    if var sent = (hello["identity"] as? [String: Any]).flatMap(AgentIdentity.init(json:)) {
        if sent.processStart == nil { sent.processStart = processStartTime(of: sent.pid) }
        return sent
    }
    let started = parent(peer), pid = started > 1 ? started : peer
    return AgentIdentity(agent: agent, session: "pid \(pid)", pid: pid, processStart: processStartTime(of: pid))
}
func parentProcess(of pid: Int32) -> Int32 {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    return pid > 0 && sysctl(&name, 4, &info, &size, nil, 0) == 0 && size > 0 ? info.kp_eproc.e_ppid : 0
}
func peerProcess(of fd: Int32) -> Int32 {
    var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 ? pid : 0
}

// MARK: - Unix socket & peer identity helpers (shared by Daemon and Browser)

func withAddress<T>(_ socket: URL, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(socket.path.utf8.prefix($0.count - 1))) }
    return withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

func readLines(_ fd: Int32, beforeReadAtBoundary: (() -> Void)? = nil, _ each: (Data) -> Bool) {
    var buf = Data(), chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        if buf.isEmpty { beforeReadAtBoundary?() }
        let n = read(fd, &chunk, chunk.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return }
        buf.append(contentsOf: chunk[0..<n])
        while let nl = buf.firstIndex(of: 0x0a) {
            let line = Data(buf[buf.startIndex..<nl])
            buf.removeSubrange(buf.startIndex...nl)
            if !autoreleasepool(invoking: { each(line) }) { return }
        }
        if buf.isEmpty { buf = Data() }
    }
}

func acceptClient(_ server: Int32) -> Int32? {
    let c = accept(server, nil, nil)
    if c >= 0 { return c }
    if errno != EINTR && errno != ECONNABORTED { usleep(200_000) }
    return nil
}

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        var off = 0
        while off < raw.count {
            let n = write(fd, raw.baseAddress! + off, raw.count - off)
            if n <= 0 { return false }
            off += n
        }
        return true
    }
}

func connectSocket(_ socket: URL) -> Int32? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    if withAddress(socket, { Darwin.connect(fd, $0, $1) }) == 0 { return fd }
    close(fd)
    return nil
}

func executablePath(of pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
}

func refusal(of client: Int32, host: String?) -> String? {
    var uid: uid_t = 0, gid: gid_t = 0, pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
    guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return "a program of another user" }
    guard getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0,
          let peer = executablePath(of: pid) else { return "an unknown program" }
    return peer == host ? nil : peer
}
