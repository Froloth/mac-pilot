// Shared simulator session claims/requests/sessions (mirrored in sim-pilot.swift) plus daemon-side helpers below END.
import Foundation

// BEGIN simulator-collab-core
struct AgentIdentity: Equatable {
    var agent, session: String, project = "", thread = "", pid: Int32
    var label: String { project.isEmpty ? agent : "\(agent) · \(project)" }
    var json: [String: Any] { ["agent": agent, "session": session, "project": project, "thread": thread, "pid": Int(pid)] }
    func isSame(_ other: AgentIdentity) -> Bool { other.session == session || other.pid == pid }
    func owns(_ claim: DeviceClaim) -> Bool { claim.by == session || claim.pid == pid }
    init(agent: String, session: String, project: String = "", thread: String = "", pid: Int32) {
        (self.agent, self.session, self.project, self.thread, self.pid) = (agent, session, project, thread, pid)
    }
    init?(json: [String: Any]) {
        guard let session = json["session"] as? String, !session.isEmpty, let pid = (json["pid"] as? NSNumber)?.int32Value, pid > 0 else { return nil }
        self.init(agent: json["agent"] as? String ?? "?", session: session, project: json["project"] as? String ?? "",
                  thread: json["thread"] as? String ?? "", pid: pid)
    }
    static func detect(environment env: [String: String], directory: String, parent: Int32, fallbackAgent: String? = nil) -> AgentIdentity {
        let claude = env["CLAUDECODE"] != nil || env.keys.contains { $0.hasPrefix("CLAUDE_CODE_") }, codex = env.keys.contains { $0.hasPrefix("CODEX_") }
        let session = ["CLAUDE_CODE_HOST_SESSION_ID", "CLAUDE_CODE_SESSION_ID", "CODEX_SESSION_ID", "CODEX_THREAD_ID"]
            .lazy.compactMap { env[$0] }.first { !$0.isEmpty } ?? "pid \(parent)"
        return AgentIdentity(agent: claude ? "Claude Code" : codex ? "Codex" : fallbackAgent ?? "terminal", session: session,
                             project: collaborationProjectName(env["CLAUDE_PROJECT_DIR"] ?? directory),
                             thread: env["T3CODE_THREAD_ID"] ?? "", pid: Int32(env["CLAUDE_PID"] ?? "") ?? parent)
    }
}
func collaborationProjectName(_ directory: String) -> String {
    let start = URL(fileURLWithPath: directory).standardizedFileURL, home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    var url = start
    for _ in 0..<32 where url.path != "/" && url.path != home {
        if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url.lastPathComponent }
        url = url.deletingLastPathComponent()
    }
    return start.path == "/" || start.path == home ? "" : start.lastPathComponent
}
func collaborationStamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
func collaborationDate(_ text: String) -> Date? { ISO8601DateFormatter().date(from: text) }
func collaborationProcessAlive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }
struct DeviceClaim: Equatable {
    var by, note: String, pid: Int32, since: String, agent = "", project = "", thread = "", auto = false, lastUsed = ""
    init(identity: AgentIdentity, note: String, auto: Bool, now: Date) {
        let s = collaborationStamp(now)
        (by, self.note, pid, since, agent, project, thread, self.auto, lastUsed) = (identity.session, note, identity.pid, s, identity.agent, identity.project, identity.thread, auto, s)
    }
    init?(json: [String: Any]) {
        guard let by = json["by"] as? String, let pid = (json["pid"] as? NSNumber)?.int32Value else { return nil }
        let s = json["since"] as? String ?? ""
        (self.by, self.pid, note, since, agent, project, thread, auto, lastUsed) = (
            by, pid, json["note"] as? String ?? "", s, json["agent"] as? String ?? "", json["project"] as? String ?? "",
            json["thread"] as? String ?? "", json["auto"] as? Bool ?? false, json["lastUsed"] as? String ?? s)
    }
    var json: [String: Any] { ["by": by, "note": note, "pid": Int(pid), "since": since, "agent": agent, "project": project, "thread": thread, "auto": auto, "lastUsed": lastUsed] }
    var who: String { agent.isEmpty ? by : project.isEmpty ? agent : "\(agent) · \(project)" }
    var label: String { note.isEmpty ? who : agent.isEmpty ? note : "\(who) · \(note)" }
}
struct DeviceRequest: Equatable {
    var udid: String, from: AgentIdentity, note, at: String, declined = ""
    init(udid: String, from: AgentIdentity, note: String, now: Date) { (self.udid, self.from, self.note, at) = (udid.uppercased(), from, note, collaborationStamp(now)) }
    init?(json: [String: Any]) {
        guard let udid = json["udid"] as? String, let from = (json["from"] as? [String: Any]).flatMap(AgentIdentity.init(json:)) else { return nil }
        (self.udid, self.from, note, at, declined) = (udid.uppercased(), from, json["note"] as? String ?? "", json["at"] as? String ?? "", json["declined"] as? String ?? "")
    }
    var json: [String: Any] { ["udid": udid, "from": from.json, "note": note, "at": at, "declined": declined] }
    var label: String { note.isEmpty ? from.label : "\(from.label) · \(note)" }
}
let collaborationAutoClaimIdle: TimeInterval = 30 * 60, collaborationRequestLifetime: TimeInterval = 30 * 60, collaborationTouchInterval: TimeInterval = 60
func liveClaims(_ all: [String: DeviceClaim], booted: Set<String>?, alive: (Int32) -> Bool, now: Date) -> [String: DeviceClaim] {
    all.filter { id, c in (booted == nil || booted!.contains(id)) && alive(c.pid) && !(c.auto && collaborationDate(c.lastUsed).map { now.timeIntervalSince($0) > collaborationAutoClaimIdle } == true) }
}
func liveRequests(_ all: [DeviceRequest], claims: [String: DeviceClaim], alive: (Int32) -> Bool, now: Date) -> [DeviceRequest] {
    all.filter { r in
        guard alive(r.from.pid), let h = claims[r.udid], !r.from.owns(h), let asked = collaborationDate(r.at) else { return false }
        return now.timeIntervalSince(asked) <= collaborationRequestLifetime
    }
}
func recordSimulatorUse(_ claims: inout [String: DeviceClaim], udid: String, identity: AgentIdentity, now: Date) -> (holder: DeviceClaim?, changed: Bool) {
    let key = udid.uppercased()
    guard var c = claims[key] else { claims[key] = DeviceClaim(identity: identity, note: "", auto: true, now: now); return (nil, true) }
    guard identity.owns(c) else { return (c, false) }
    if let used = collaborationDate(c.lastUsed), now.timeIntervalSince(used) < collaborationTouchInterval { return (nil, false) }
    c.lastUsed = collaborationStamp(now); claims[key] = c; return (nil, true)
}
func touchSession(_ sessions: inout [String: [String: Any]], identity: AgentIdentity, via: String, now: Date) -> Bool {
    let key = sessions[identity.session] != nil ? identity.session
        : sessions.first { ($0.value["pid"] as? NSNumber)?.int32Value == identity.pid }?.key ?? identity.session
    var entry = sessions[key] ?? ["firstSeen": collaborationStamp(now)], tools = entry["via"] as? [String] ?? []
    if tools.contains(via), let seen = (entry["lastSeen"] as? String).flatMap(collaborationDate), now.timeIntervalSince(seen) < collaborationTouchInterval { return false }
    if !tools.contains(via) { tools.append(via) }
    entry.merge(identity.json) { _, new in new }; entry["via"] = tools.sorted(); entry["lastSeen"] = collaborationStamp(now); sessions[key] = entry
    return true
}
struct CollaborationStore {
    let folder: URL
    static var standard: CollaborationStore {
        if let p = ProcessInfo.processInfo.environment["SIM_PILOT_STATE_DIR"], !p.isEmpty { return CollaborationStore(folder: URL(fileURLWithPath: p)) }
        return CollaborationStore(folder: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/sim-pilot"))
    }
    private func read(_ name: String) -> Any? { (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap { try? JSONSerialization.jsonObject(with: $0) } }
    private func write(_ name: String, _ obj: Any) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: folder.appendingPathComponent(name), options: .atomic) }
    }
    func locked<T>(file: String = "state.lock", _ body: () throws -> T) rethrows -> T {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.appendingPathComponent(file).path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return try body() }
        defer { flock(fd, LOCK_UN); close(fd) }; flock(fd, LOCK_EX); return try body()
    }
    func update<T>(booted: Set<String>? = nil, now: Date = Date(), alive: (Int32) -> Bool = collaborationProcessAlive,
                   _ body: (inout [String: DeviceClaim], inout [DeviceRequest]) throws -> T) rethrows -> T {
        try locked {
            let oldC = Dictionary((read("claims.json") as? [String: [String: Any]] ?? [:]).compactMap { k, v in DeviceClaim(json: v).map { (k.uppercased(), $0) } }, uniquingKeysWith: { _, b in b })
            let oldR = (read("requests.json") as? [[String: Any]] ?? []).compactMap(DeviceRequest.init(json:))
            var claims = liveClaims(oldC, booted: booted, alive: alive, now: now), reqs = liveRequests(oldR, claims: claims, alive: alive, now: now)
            let result = try body(&claims, &reqs)
            reqs = liveRequests(reqs, claims: claims, alive: alive, now: now)
            if claims != oldC { write("claims.json", claims.mapValues(\.json)) }
            if reqs != oldR { write("requests.json", reqs.map(\.json)) }
            return result
        }
    }
    func state(booted: Set<String>? = nil, now: Date = Date()) -> (claims: [String: DeviceClaim], requests: [DeviceRequest]) { update(booted: booted, now: now) { ($0, $1) } }
    @discardableResult
    func sessions(seen identity: AgentIdentity? = nil, via: String = "", now: Date = Date(), alive: (Int32) -> Bool = collaborationProcessAlive) -> [String: [String: Any]] {
        locked {
            let stored = read("sessions.json") as? [String: [String: Any]] ?? [:]
            var sessions = stored.filter { alive(($0.value["pid"] as? NSNumber)?.int32Value ?? 0) }, changed = sessions.count != stored.count
            if let identity, touchSession(&sessions, identity: identity, via: via, now: now) { changed = true }
            if changed { write("sessions.json", sessions) }
            return sessions
        }
    }
}
// END simulator-collab-core

func agentIdentity(hello: [String: Any], agent: String, peer: Int32, parent: (Int32) -> Int32 = parentProcess) -> AgentIdentity {
    if let sent = (hello["identity"] as? [String: Any]).flatMap(AgentIdentity.init(json:)) { return sent }
    let started = parent(peer), pid = started > 1 ? started : peer
    return AgentIdentity(agent: agent, session: "pid \(pid)", pid: pid)
}
func parentProcess(of pid: Int32) -> Int32 {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    return pid > 0 && sysctl(&name, 4, &info, &size, nil, 0) == 0 && size > 0 ? info.kp_eproc.e_ppid : 0
}
func peerProcess(of fd: Int32) -> Int32 {
    var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 ? pid : 0
}
private var collaborationNoticeTimes: [String: Date] = [:]; private let collaborationNoticeLock = NSLock()
let collaborationNoticeInterval: TimeInterval = 120
private func noticeDue(_ key: String, now: Date) -> Bool {
    collaborationNoticeLock.withLock {
        if let last = collaborationNoticeTimes[key], now.timeIntervalSince(last) < collaborationNoticeInterval { return false }
        collaborationNoticeTimes[key] = now; return true
    }
}
func simulatorCollaborationNotice(udid: String, name: String, mutates: Bool, identity: AgentIdentity,
                                  store: CollaborationStore = .standard, now: Date = Date()) -> String? {
    let key = udid.uppercased()
    let (holder, waiting): (DeviceClaim?, [DeviceRequest]) = store.update(now: now) { claims, requests in
        let h = mutates ? recordSimulatorUse(&claims, udid: key, identity: identity, now: now).holder : nil
        return (h, (claims[key].map(identity.owns) ?? false) ? requests.filter { $0.udid == key && $0.declined.isEmpty } : [])
    }
    if let holder, noticeDue("\(identity.session)|\(key)|held", now: now) {
        return "Notice: \(name) is in use by another agent session (\(holder.label), since \(holder.since)). Your input reached the same device. Stop and ask the user, or ask that session for the device: sim-pilot request --udid \(key) --note \"<why>\"."
    }
    if !waiting.isEmpty, noticeDue("\(identity.session)|\(key)|wanted", now: now) {
        let who = waiting.map { "\($0.label) (session \($0.from.session))" }.joined(separator: "; ")
        return "Notice: another agent session waits for \(name): \(who). When you are done: sim-pilot release --udid \(key) (add --to <session> to hand it over). To keep it: sim-pilot decline --udid \(key) --note \"<until when>\"."
    }
    return nil
}
func simulatorCollaborationLines(udids: [String], identity: AgentIdentity?, store: CollaborationStore = .standard) -> [String: String] {
    let state = store.state()
    return Dictionary(uniqueKeysWithValues: udids.map { $0.uppercased() }.compactMap { udid -> (String, String)? in
        guard let c = state.claims[udid] else { return nil }
        var line = identity?.owns(c) == true ? "used by this session" + (c.note.isEmpty ? "" : " (\(c.note))") : "used by \(c.label)"
        let waiting = state.requests.filter { $0.udid == udid && $0.declined.isEmpty }.map(\.label)
        if !waiting.isEmpty { line += "; waited for by " + waiting.joined(separator: ", ") }
        return (udid, line)
    })
}
func simulatorClaimByAnother(udid: String, identity: AgentIdentity?, store: CollaborationStore = .standard, now: Date = Date()) -> DeviceClaim? {
    guard let claim = store.state(now: now).claims[udid.uppercased()] else { return nil }
    return identity?.owns(claim) == true ? nil : claim
}
