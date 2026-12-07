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

/// The only follow-up mac-cu suggests. It is always a read-only observation: no input, foreground, receipt or chain.
enum SafeNextCall {
    case getAppState(app: String, screenshot: Bool)
    var json: [String: Any] {
        switch self {
        case let .getAppState(app, shot):
            var arguments: [String: Any] = ["app": app]; if shot { arguments["screenshot"] = true }
            return ["tool": "get_app_state", "arguments": arguments]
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

func makeMenuItem(_ title: String, action: Selector? = nil, target: AnyObject? = nil, key: String = "",
                  rep: Any? = nil, state: NSControl.StateValue = .off, enabled: Bool = true) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.target = target
    item.representedObject = rep
    item.state = state
    item.isEnabled = enabled
    return item
}

// MARK: - Unix socket & peer identity helpers (shared by Daemon, Browser, WebInspector)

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
