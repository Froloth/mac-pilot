// sim-pilot: iOS simulator launch/log/media/collaboration/budget CLI (standalone; xcrun/Foundation only).
import Foundation

let version = "1.6.0", realBundle = "com.kakao.talk", exitBudgetFull: Int32 = 3, exitOwnedByOther: Int32 = 4
let schemes: [(name: String, bundle: String)] = [
    ("Inhouse(iTeam)-Debug", "com.kakao.iPart.Talk"), ("Sandbox(iTeam)", "com.kakao.iPart.sandbox.Talk"),
    ("Real", "com.kakao.talk"), ("Alpha(iTeam)", "com.kakao.iPart.alpha.Talk"), ("Beta(CI)", "com.kakao.iPart.beta.Talk"),
]
let realWarning = "Real 스킴(com.kakao.talk)은 실서비스 앱이라 로그에 실제 계정 정보가 나올 수 있습니다. 사용자에게 확인을 받은 뒤 --allow-real을 붙이세요."

func warn(_ message: String) { FileHandle.standardError.write(Data("sim-pilot: \(message)\n".utf8)) }
func fail(_ message: String) -> Never { warn(message); exit(1) }
func printJSON(_ object: Any) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
}
func readPlist(_ url: URL) -> [String: Any]? {
    (try? Data(contentsOf: url)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
}
func makeProcess(_ path: String, _ args: [String], dir: String? = nil, env: [String: String] = [:]) -> Process {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    if let dir { p.currentDirectoryURL = URL(fileURLWithPath: dir) }
    if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
    return p
}
@discardableResult
func run(_ args: [String], dir: String? = nil, env: [String: String] = [:]) -> (status: Int32, output: String, error: String) {
    let p = makeProcess("/usr/bin/xcrun", args, dir: dir, env: env), out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err
    do { try p.run() } catch { return (127, "", "\(error)") }
    let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
}
func stream(_ args: [String], filter: String?, seconds: Int, env: [String: String] = [:], onEnd: () -> Void = {}) {
    let p = makeProcess("/usr/bin/xcrun", args, env: env), pipe = Pipe(), lock = NSLock()
    var buffer = Data(); p.standardOutput = pipe; p.standardError = pipe
    pipe.fileHandleForReading.readabilityHandler = { handle in
        let chunk = handle.availableData
        lock.withLock {
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                if line.hasPrefix("getpwuid_r did not find") || (filter != nil && !line.localizedCaseInsensitiveContains(filter!)) { continue }
                print(line); fflush(stdout)
            }
        }
    }
    signal(SIGINT, SIG_IGN)
    let sig = DispatchSource.makeSignalSource(signal: SIGINT); sig.setEventHandler { p.terminate() }; sig.resume()
    do { try p.run() } catch { fail("\(args.joined(separator: " ")) 실행 실패: \(error)") }
    if seconds > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) { if p.isRunning { p.terminate() } } }
    p.waitUntilExit(); pipe.fileHandleForReading.readabilityHandler = nil; onEnd()
}

struct Options {
    var values: [String: String] = [:], flags: Set<String> = []
    init(_ arguments: ArraySlice<String>, flags known: Set<String>) {
        var rest = arguments.makeIterator()
        while let arg = rest.next() {
            guard arg.hasPrefix("--") else { fail("알 수 없는 인자: \(arg)") }
            let key = String(arg.dropFirst(2))
            if known.contains(key) { flags.insert(key); continue }
            guard let val = rest.next() else { fail("\(arg)에 값이 필요합니다.") }
            values[key] = val
        }
    }
    func require(_ key: String) -> String {
        guard let v = values[key], !v.isEmpty else { fail("--\(key)가 필요합니다.") }; return v
    }
    func int(_ key: String, default fallback: Int) -> Int {
        guard let t = values[key] else { return fallback }
        guard let n = Int(t) else { fail("--\(key)는 정수여야 합니다: \(t)") }; return n
    }
}

func simctlDevices(previews: Bool = false, bootedOnly: Bool = false) -> [(device: BudgetSimulator, booted: Bool)] {
    let args = ["simctl"] + (previews ? ["--set", "previews"] : []) + ["list", "devices"] + (bootedOnly ? ["booted", "-j"] : ["-j"])
    let res = run(args)
    guard res.status == 0, let json = try? JSONSerialization.jsonObject(with: Data(res.output.utf8)) as? [String: Any],
          let byRuntime = json["devices"] as? [String: [[String: Any]]] else {
        if previews { return [] }
        fail("simctl이 시뮬레이터 목록을 주지 않았습니다: \(res.error)")
    }
    let list = byRuntime.flatMap { runtime, items -> [(BudgetSimulator, Bool)] in
        let label = runtime.components(separatedBy: "SimRuntime.").last?.replacingOccurrences(of: "-", with: ".")
            .replacingOccurrences(of: "iOS.", with: "iOS ") ?? runtime
        return items.compactMap { d in
            let booted = d["state"] as? String == "Booted"
            guard bootedOnly ? booted : (d["isAvailable"] as? Bool ?? true) else { return nil }
            let raw = d["udid"] as? String ?? ""
            return (BudgetSimulator(udid: bootedOnly ? raw : raw.uppercased(), name: d["name"] as? String ?? "", runtime: label, previews: previews), booted)
        }
    }
    return bootedOnly ? list.sorted { $0.0.name < $1.0.name } : list.sorted { ($0.0.name, $0.0.runtime, $0.0.udid) < ($1.0.name, $1.0.runtime, $1.0.udid) }
}
func bootedDevices() -> [BudgetSimulator] { simctlDevices(bootedOnly: true).map(\.device) }
func bootedUDIDs() -> Set<String> { Set(bootedDevices().map { $0.udid.uppercased() }) }
func isInstalled(_ udid: String, _ bundle: String) -> Bool { run(["simctl", "get_app_container", udid, bundle]).status == 0 }
func bootedDevice(_ udid: String) -> BudgetSimulator {
    guard let d = bootedDevices().first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
        fail("\(udid)는 부팅된 시뮬레이터가 아닙니다. sim-pilot devices로 확인하세요.")
    }
    return d
}
func builtApp(_ scheme: String, bundle: String, root: String) -> String? {
    let fm = FileManager.default, derived = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/Xcode/DerivedData")
    let rootPath = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
    var newest: (path: String, date: Date)?
    for project in (try? fm.contentsOfDirectory(atPath: derived.path)) ?? [] where project.hasPrefix("Talk-") {
        guard let ws = readPlist(derived.appendingPathComponent("\(project)/info.plist"))?["WorkspacePath"] as? String,
              URL(fileURLWithPath: ws).standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(rootPath + "/") else { continue }
        let products = derived.appendingPathComponent("\(project)/Build/Products/\(scheme)-iphonesimulator")
        for name in (try? fm.contentsOfDirectory(atPath: products.path)) ?? [] where name.hasSuffix(".app") {
            let app = products.appendingPathComponent(name)
            guard readPlist(app.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String == bundle,
                  let date = (try? fm.attributesOfItem(atPath: app.path))?[.modificationDate] as? Date else { continue }
            if newest == nil || date > newest!.date { newest = (app.path, date) }
        }
    }
    return newest?.path
}
func target(_ options: Options) -> (scheme: String?, bundle: String) {
    let resolved: (String?, String)
    if let bundle = options.values["bundle"] { resolved = (schemes.first { $0.bundle == bundle }?.name, bundle) }
    else {
        let scheme = options.require("scheme")
        guard let bundle = schemes.first(where: { $0.name == scheme })?.bundle else {
            fail("알 수 없는 스킴: \(scheme). 스킴: \(schemes.map(\.name).joined(separator: ", ")). 다른 앱은 --bundle로 지정하세요.")
        }
        resolved = (scheme, bundle)
    }
    if resolved.1 == realBundle && !options.flags.contains("allow-real") { fail(realWarning) }
    return resolved
}
func ensureInstalled(_ device: BudgetSimulator, scheme: String?, bundle: String, options: Options) {
    let force = options.flags.contains("build")
    if !force && !options.flags.contains("reinstall") && isInstalled(device.udid, bundle) { return }
    guard let scheme else { fail("\(bundle)이 \(device.name)에 설치돼 있지 않습니다. 스킴 앱이 아니면 직접 설치하세요.") }
    let root = options.values["project-root"] ?? FileManager.default.currentDirectoryPath
    guard FileManager.default.fileExists(atPath: root + "/Scripts/build.sh") else {
        fail("\(root)에 Scripts/build.sh가 없습니다. KakaoTalk 레포 루트를 --project-root로 지정하세요.")
    }
    var app = force ? nil : builtApp(scheme, bundle: bundle, root: root)
    if app == nil {
        print("[\(scheme)] ./Scripts/build.sh로 빌드합니다 (수 분 걸릴 수 있음)…")
        let build = makeProcess(root + "/Scripts/build.sh", [scheme], dir: root)
        do { try build.run() } catch { fail("빌드를 시작하지 못했습니다: \(error)") }
        build.waitUntilExit()
        guard build.terminationStatus == 0 else { fail("빌드가 실패했습니다(종료 코드 \(build.terminationStatus)).") }
        app = builtApp(scheme, bundle: bundle, root: root)
        guard app != nil else { fail("빌드 결과물(\(scheme)-iphonesimulator, \(bundle))을 DerivedData에서 찾지 못했습니다.") }
    }
    print("[\(scheme)] \(device.name)에 설치합니다…")
    let install = run(["simctl", "install", device.udid, app!])
    guard install.status == 0 else { fail("설치가 실패했습니다: \(install.error)") }
}
func devicectlResult(_ udid: String, _ args: [String]) -> [String: Any]? {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("sim-pilot-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    guard run(["devicectl", "device"] + args + ["--device", udid, "--quiet", "--json-output", file.path]).status == 0,
          let data = try? Data(contentsOf: file) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["result"] as? [String: Any]
}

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

// BEGIN simulator-budget-core
struct SimulatorBudgetConfig: Equatable {
    var manualTotal: Int?, autoShutdown = false, idleMinutes = 15
    static let maximumTotal = 12
    static var fileURL: URL {
        if let p = ProcessInfo.processInfo.environment["SIM_PILOT_BUDGET_FILE"], !p.isEmpty { return URL(fileURLWithPath: p) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/sim-pilot/budget.json")
    }
    static func parse(_ data: Data?) -> SimulatorBudgetConfig {
        let num: (Any?) -> Int? = { ($0 as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue } }
        var cfg = SimulatorBudgetConfig()
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return cfg }
        if let t = num(json["limit"]) { cfg.manualTotal = min(max(t, 1), maximumTotal) }
        if let s = json["autoShutdown"] as? [String: Any] {
            cfg.autoShutdown = s["enabled"] as? Bool ?? false
            if let m = num(s["idleMinutes"]) { cfg.idleMinutes = min(max(m, 1), 24 * 60) }
        }
        return cfg
    }
    static func load() -> SimulatorBudgetConfig { parse(try? Data(contentsOf: fileURL)) }
    var encoded: Data {
        (try? JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "limit": manualTotal.map { $0 as Any } ?? "auto",
            "autoShutdown": ["enabled": autoShutdown, "idleMinutes": idleMinutes]] as [String: Any], options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
    func save() throws {
        try FileManager.default.createDirectory(at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded.write(to: Self.fileURL, options: .atomic)
    }
}
struct SimulatorBudgetLimits: Equatable { let total, defaultSet: Int, automatic: Bool, memoryGiB: Int, freeDiskGiB: Int?, automaticTotal: Int }
struct BudgetSimulator: Equatable { let udid, name, runtime: String, previews: Bool }
struct SimulatorProcessUse: Equatable { var owners: [SimulatorOwner] = [], apps: Set<Int32> = [] }
struct SimulatorOwner: Equatable {
    let kind, by: String, pid: Int32
    var json: [String: Any] { ["kind": kind, "by": by, "pid": Int(pid)] }
}
struct BudgetProcess: Equatable {
    let pid, parent: Int32, command: String
    var name: String { String(command.split(separator: " ", maxSplits: 1).first?.split(separator: "/").last ?? "") }
}
struct SimulatorBudgetCount: Equatable {
    let total, defaultSet, previews: Int
    init(_ devices: [BudgetSimulator]) { total = devices.count; previews = devices.filter(\.previews).count; defaultSet = total - previews }
    func isOver(_ l: SimulatorBudgetLimits) -> Bool { total > l.total || defaultSet > l.defaultSet }
    func fits(_ l: SimulatorBudgetLimits, previews: Bool) -> Bool { total < l.total && (previews || defaultSet < l.defaultSet) }
    func excess(_ l: SimulatorBudgetLimits) -> Int { min(defaultSet, max(total - l.total, defaultSet - l.defaultSet, 0)) }
}
func simulatorBudgetLimits(_ config: SimulatorBudgetConfig, memoryBytes: UInt64, freeDiskBytes: Int64?) -> SimulatorBudgetLimits {
    let gib: UInt64 = 1 << 30, mem = Int((memoryBytes + gib / 2) / gib), disk = freeDiskBytes.map { Int(max($0, 0) / Int64(gib)) }
    let auto = min(max(1, mem / 8), disk.map { $0 < 15 ? 1 : $0 < 30 ? 2 : Int.max } ?? Int.max, SimulatorBudgetConfig.maximumTotal)
    let total = config.manualTotal ?? auto
    return SimulatorBudgetLimits(total: total, defaultSet: max(1, total - 1), automatic: config.manualTotal == nil,
                                 memoryGiB: mem, freeDiskGiB: disk, automaticTotal: auto)
}
func currentSimulatorBudgetLimits(_ config: SimulatorBudgetConfig = .load()) -> SimulatorBudgetLimits {
    var info = statfs()
    let free = statfs("/System/Volumes/Data", &info) == 0 ? Int64(info.f_bavail) * Int64(info.f_bsize) : nil
    return simulatorBudgetLimits(config, memoryBytes: ProcessInfo.processInfo.physicalMemory, freeDiskBytes: free)
}
func parseBudgetProcesses(_ text: String) -> [BudgetProcess] {
    text.split(separator: "\n").compactMap { line in
        let p = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard p.count == 3, let pid = Int32(p[0]), let ppid = Int32(p[1]) else { return nil }
        return BudgetProcess(pid: pid, parent: ppid, command: String(p[2]))
    }
}
func readBudgetProcesses() -> [BudgetProcess] {
    let proc = Process(), pipe = Pipe()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps"); proc.arguments = ["-axww", "-o", "pid=,ppid=,command="]
    proc.standardOutput = pipe; proc.standardError = FileHandle.nullDevice
    guard (try? proc.run()) != nil else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); proc.waitUntilExit()
    return parseBudgetProcesses(String(decoding: data, as: UTF8.self))
}
func simulatorProcessUse(udids: [String], processes: [BudgetProcess], ignoring: Set<Int32>) -> [String: SimulatorProcessUse] {
    let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    let roots = Dictionary(processes.compactMap { p -> (Int32, String)? in
        guard p.name == "launchd_sim", let id = udids.first(where: { p.command.range(of: $0, options: .caseInsensitive) != nil }) else { return nil }
        return (p.pid, id)
    }, uniquingKeysWith: { a, _ in a })
    func origin(_ p: BudgetProcess) -> (device: String?, ignored: Bool) {
        var cur = p
        for _ in 0..<64 {
            if let id = roots[cur.pid] { return (id, false) }
            if ignoring.contains(cur.pid) { return (nil, true) }
            guard cur.parent > 1, let parent = byPID[cur.parent] else { break }
            cur = parent
        }
        return (nil, false)
    }
    var use = Dictionary(udids.map { ($0, SimulatorProcessUse()) }, uniquingKeysWith: { a, _ in a })
    for p in processes where roots[p.pid] == nil {
        let from = origin(p)
        if let id = from.device {
            guard p.command.contains("/data/Containers/Bundle/Application/") else { continue }
            use[id]?.apps.insert(p.pid)
            if p.command.contains("-Runner.app/") { use[id]?.owners.append(SimulatorOwner(kind: "test-runner", by: p.name, pid: p.pid)) }
        } else if !from.ignored, !p.command.contains("devicectl device info ") {
            for id in udids where p.command.range(of: id, options: .caseInsensitive) != nil {
                use[id]?.owners.append(SimulatorOwner(kind: "process", by: p.name, pid: p.pid))
            }
        }
    }
    return use
}
func budgetProcessAncestors(of pid: Int32, in processes: [BudgetProcess]) -> Set<Int32> {
    let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    var out: Set<Int32> = [pid], cur = pid
    while let p = byPID[cur], p.parent > 1, out.insert(p.parent).inserted { cur = p.parent }
    return out
}
func budgetProcessStart(_ pid: Int32) -> Date? {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
    let s = info.kp_proc.p_starttime
    return Date(timeIntervalSince1970: TimeInterval(s.tv_sec) + TimeInterval(s.tv_usec) / 1_000_000)
}
func agentDeviceOwners(files: [Data], start: (Int32) -> Date? = budgetProcessStart) -> (owners: [String: [SimulatorOwner]], unreadable: Int) {
    let fmt = DateFormatter(); fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    var owners: [String: [SimulatorOwner]] = [:], unreadable = 0
    for data in files {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dev = json["device"] as? [String: Any], let udid = dev["id"] as? String,
              let pid = (json["ownerPid"] as? NSNumber)?.int32Value else { unreadable += 1; continue }
        guard dev["kind"] as? String ?? "simulator" == "simulator", let started = start(pid) else { continue }
        if let t = json["ownerStartTime"] as? String,
           let claimed = fmt.date(from: t.split(separator: " ").joined(separator: " ")),
           abs(claimed.timeIntervalSince(started)) > 2 { continue }
        let by = [json["session"] as? String, (json["workspace"] as? String).map { ($0 as NSString).lastPathComponent }].compactMap { $0 }.joined(separator: " · ")
        owners[udid.uppercased(), default: []].append(SimulatorOwner(kind: "agent-device", by: by.isEmpty ? "agent-device" : by, pid: pid))
    }
    return (owners, unreadable)
}
func readAgentDeviceOwners() -> (owners: [String: [SimulatorOwner]], unreadable: Int) {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agent-device/device-claims")
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    return agentDeviceOwners(files: files.filter { $0.pathExtension == "json" }.compactMap { try? Data(contentsOf: $0) })
}
func simulatorIdleSince(previous: [String: Date], previousApps: [String: Set<Int32>], devices: [BudgetSimulator],
                        owners: [String: [SimulatorOwner]], apps: [String: Set<Int32>], userActive: Bool, now: Date) -> [String: Date] {
    Dictionary(uniqueKeysWithValues: devices.compactMap { d -> (String, Date)? in
        guard !d.previews, owners[d.udid, default: []].isEmpty else { return nil }
        return (d.udid, (!userActive && previousApps[d.udid] == apps[d.udid, default: []]) ? (previous[d.udid] ?? now) : now)
    })
}
func simulatorShutdownCandidates(devices: [BudgetSimulator], owners: [String: [SimulatorOwner]], idleSince: [String: Date],
                                 limits: SimulatorBudgetLimits, config: SimulatorBudgetConfig, now: Date) -> [BudgetSimulator] {
    let need = config.autoShutdown ? SimulatorBudgetCount(devices).excess(limits) : 0, idle = TimeInterval(config.idleMinutes * 60)
    guard need > 0 else { return [] }
    return devices.compactMap { d -> (BudgetSimulator, Date)? in
        guard !d.previews, owners[d.udid, default: []].isEmpty, let since = idleSince[d.udid], now.timeIntervalSince(since) >= idle else { return nil }
        return (d, since)
    }.sorted { ($0.1, $0.0.udid) < ($1.1, $1.0.udid) }.prefix(need).map(\.0)
}
// END simulator-budget-core

let store = CollaborationStore.standard
let me = AgentIdentity.detect(environment: ProcessInfo.processInfo.environment, directory: FileManager.default.currentDirectoryPath, parent: getppid())

func liveBootedState() -> (devices: [BudgetSimulator], names: [String: String], claims: [String: DeviceClaim], requests: [DeviceRequest]) {
    let devices = bootedDevices(), names = Dictionary(devices.map { ($0.udid.uppercased(), $0.name) }, uniquingKeysWith: { a, _ in a })
    let state = store.state(booted: Set(names.keys))
    return (devices, names, state.claims, state.requests)
}
func claimRow(_ c: DeviceClaim, _ requests: [DeviceRequest]) -> [String: Any] {
    var row: [String: Any] = ["claimed_by": c.label, "since": c.since, "mine": me.owns(c), "session": c.by]
    if !c.agent.isEmpty { row["agent"] = c.agent }
    if !c.project.isEmpty { row["project"] = c.project }
    if c.auto { row["auto"] = true }
    let waiting = requests.filter { $0.declined.isEmpty }.map(\.label)
    if !waiting.isEmpty { row["requested_by"] = waiting }
    return row
}
func deviceRow(_ d: BudgetSimulator, claims: [String: DeviceClaim], requests: [DeviceRequest], extra: [String: Any] = [:]) -> [String: Any] {
    var row: [String: Any] = ["udid": d.udid, "name": d.name, "runtime": d.runtime].merging(extra) { _, new in new }
    let key = d.udid.uppercased()
    if let c = claims[key] { row.merge(claimRow(c, requests.filter { $0.udid == key })) { _, new in new } }
    return row
}
func holderJSON(_ c: DeviceClaim) -> [String: Any] {
    ["label": c.label, "agent": c.agent, "project": c.project, "session": c.by, "note": c.note, "since": c.since, "auto": c.auto]
}
func requestJSON(_ r: DeviceRequest, _ claims: [String: DeviceClaim], _ names: [String: String]) -> [String: Any] {
    var row: [String: Any] = ["udid": r.udid, "name": names[r.udid] ?? "?", "from": r.from.json, "label": r.label,
                              "note": r.note, "at": r.at, "status": r.declined.isEmpty ? "waiting" : "declined"]
    if !r.declined.isEmpty { row["answer"] = r.declined }
    if let holder = claims[r.udid] { row["holder"] = holderJSON(holder) }
    return row
}
func upsertClaim(_ claims: inout [String: DeviceClaim], udid: String, note: String?) {
    var c = claims[udid].flatMap { me.owns($0) ? $0 : nil } ?? DeviceClaim(identity: me, note: "", auto: false, now: Date())
    c.by = me.session; c.auto = false; c.lastUsed = collaborationStamp(Date())
    if let note { c.note = note }
    claims[udid] = c
}

struct BudgetState {
    let config: SimulatorBudgetConfig, limits: SimulatorBudgetLimits, all: [(device: BudgetSimulator, booted: Bool)]
    let booted: [BudgetSimulator], owners: [String: [SimulatorOwner]], mine: Set<String>, unreadableClaims: Int
    var count: SimulatorBudgetCount { SimulatorBudgetCount(booted) }
    var json: [String: Any] {
        var out: [String: Any] = [
            "configured": FileManager.default.fileExists(atPath: SimulatorBudgetConfig.fileURL.path),
            "limit": ["total": limits.total, "defaultSet": limits.defaultSet, "mode": limits.automatic ? "auto" : "manual",
                      "automaticTotal": limits.automaticTotal, "memoryGiB": limits.memoryGiB,
                      "freeDiskGiB": limits.freeDiskGiB.map { $0 as Any } ?? NSNull()] as [String: Any],
            "autoShutdown": ["enabled": config.autoShutdown, "idleMinutes": config.idleMinutes] as [String: Any],
            "booted": ["total": count.total, "defaultSet": count.defaultSet, "previews": count.previews],
            "over": count.isOver(limits),
            "canBoot": ["default": count.fits(limits, previews: false), "previews": count.fits(limits, previews: true)],
            "devices": booted.map { d -> [String: Any] in
                let list = owners[d.udid] ?? []
                return ["udid": d.udid, "name": d.name, "runtime": d.runtime, "set": d.previews ? "previews" : "default",
                        "owners": list.map(\.json), "owned": !list.isEmpty, "mine": mine.contains(d.udid)]
            },
        ]
        if unreadableClaims > 0 { out["unreadableAgentDeviceClaims"] = unreadableClaims }
        return out
    }
}
func budgetState() -> BudgetState {
    let config = SimulatorBudgetConfig.load(), all = simctlDevices(previews: false) + simctlDevices(previews: true)
    let booted = all.filter(\.booted).map(\.device), procs = readBudgetProcesses()
    let use = simulatorProcessUse(udids: booted.map(\.udid), processes: procs, ignoring: budgetProcessAncestors(of: getpid(), in: procs))
    let agents = readAgentDeviceOwners()
    var owners: [String: [SimulatorOwner]] = [:], mine: Set<String> = []
    for (udid, c) in store.state(booted: Set(booted.filter { !$0.previews }.map(\.udid))).claims {
        owners[udid, default: []].append(SimulatorOwner(kind: c.auto ? "mac-cu" : "sim-pilot", by: c.label, pid: c.pid))
        if me.owns(c) { mine.insert(udid) }
    }
    if ProcessInfo.processInfo.environment["SIM_PILOT_CHECK_RECORDS_ONLY"] == nil {
        for d in booted {
            let tools = use[d.udid]?.owners ?? []
            owners[d.udid, default: []] += (agents.owners[d.udid] ?? []) + tools
            if tools.contains(where: { budgetProcessAncestors(of: $0.pid, in: procs).contains(me.pid) }) { mine.insert(d.udid) }
        }
    }
    return BudgetState(config: config, limits: currentSimulatorBudgetLimits(config), all: all, booted: booted,
                       owners: owners, mine: mine, unreadableClaims: agents.unreadable)
}

func acquireCommand(_ options: Options) {
    let wantedUDID = options.values["udid"]?.uppercased(), wantedName = options.values["name"]
    guard (wantedUDID == nil) != (wantedName == nil) else { fail("--udid 또는 --name 중 하나가 필요합니다.") }
    let deadline = Date().addingTimeInterval(TimeInterval(options.int("wait", default: 0)))
    let lockStore = CollaborationStore(folder: SimulatorBudgetConfig.fileURL.deletingLastPathComponent())
    var owned: [String: Any]?, requested: String?
    while true {
        owned = nil
        let outcome: [String: Any]? = lockStore.locked(file: "budget.lock") {
            let state = budgetState()
            let cands = state.all.filter { !$0.device.previews && (wantedUDID != nil ? $0.device.udid == wantedUDID : $0.device.name == wantedName) }
            guard !cands.isEmpty else { fail("기본 세트에 그런 기기가 없습니다: \(wantedUDID ?? wantedName ?? ""). xcrun simctl list devices로 확인하세요.") }
            let free: (String) -> Bool = { (state.owners[$0] ?? []).isEmpty || state.mine.contains($0) }
            let pick = cands.first { $0.booted && free($0.device.udid) } ?? cands.first { !$0.booted } ?? cands[0], dev = pick.device
            if pick.booted {
                if !free(dev.udid), !options.flags.contains("force") {
                    owned = ["acquired": false, "reason": "owned", "udid": dev.udid, "name": dev.name, "owners": (state.owners[dev.udid] ?? []).map(\.json)]
                    guard Date() < deadline else { return nil }
                    let answer: String? = store.update { claims, reqs in
                        guard let holder = claims[dev.udid], !me.owns(holder) else { return nil }
                        if let mine = reqs.first(where: { $0.udid == dev.udid && $0.from.isSame(me) }) { return mine.declined.isEmpty ? nil : mine.declined }
                        reqs.append(DeviceRequest(udid: dev.udid, from: me, note: options.values["note"] ?? "", now: Date())); requested = dev.udid
                        return nil
                    }
                    if let answer {
                        owned?["reason"] = "declined"; owned?["answer"] = answer; printJSON(owned ?? [:])
                        warn("\(dev.name)를 쓰는 세션이 요청을 거절했습니다: \(answer)"); exit(exitOwnedByOther)
                    }
                    return nil
                }
            } else {
                guard state.count.fits(state.limits, previews: false) else { return nil }
                let boot = run(["simctl", "boot", dev.udid])
                guard boot.status == 0 else { fail("\(dev.name)를 켜지 못했습니다: \(boot.error.trimmingCharacters(in: .whitespacesAndNewlines))") }
            }
            store.update { claims, _ in upsertClaim(&claims, udid: dev.udid, note: options.values["note"]) }
            return ["acquired": true, "booted": pick.booted ? "already" : "now", "udid": dev.udid, "name": dev.name, "runtime": dev.runtime]
        }
        if let outcome { printJSON(outcome); return }
        if let owned, Date() >= deadline {
            if let requested { store.update { _, reqs in reqs.removeAll { $0.udid == requested && $0.from.isSame(me) } } }
            printJSON(owned)
            warn("\(owned["name"] as? String ?? "기기")는 다른 세션이 쓰는 중입니다. sim-pilot request로 요청을 남기거나 --wait <초>로 기다리고, 사용자가 함께 써도 된다고 하면 --force를 붙입니다.")
            exit(exitOwnedByOther)
        }
        guard Date() < deadline else {
            var json = budgetState().json; json["acquired"] = false; json["reason"] = "full"; printJSON(json)
            warn("동시에 켤 수 있는 시뮬레이터가 꽉 찼습니다. 새로 켜지 말고, owned가 false인 켜진 기기를 쓰거나 기다리거나 사용자에게 알립니다.")
            exit(exitBudgetFull)
        }
        Thread.sleep(forTimeInterval: min(owned == nil ? 5 : 2, max(0.5, deadline.timeIntervalSinceNow)))
    }
}

func capsCommand(_ options: Options) {
    let device = bootedDevice(options.require("udid"))
    guard let list = devicectlResult(device.udid, ["info", "details"])?["capabilities"] as? [[String: Any]] else {
        fail("devicectl이 \(device.name)의 기능 목록을 주지 않았습니다.")
    }
    let caps = Set(list.compactMap { ($0["featureIdentifier"] as? String)?.replacingOccurrences(of: "com.apple.coredevice.feature.", with: "") })
    let screens = (devicectlResult(device.udid, ["info", "displays"])?["displays"] as? [[String: Any]] ?? [])
        .filter { ($0["type"] as? [String: Any])?["integrated"] != nil }.count
    let fold = screens > 1, d = "devicectl device ", m = "mac-cu simulator "
    let rows: [(String, String, Bool, String)] = [
        ("Face ID 등록·인증", "simulatefaceid", false, "\(d)settings biometrics / simulate biometrics"),
        ("Touch ID 등록·인증", "simulatetouchid", false, "\(d)settings biometrics / simulate biometrics"),
        ("회전", "remote.devicecontrol.orientation", false, fold ? "\(m)rotate (orientation set은 적용 안 됨)" : "\(d)orientation set 또는 \(m)rotate"),
        ("접기·펴기(힌지)", "remote.hid.vendordefined", true, "\(m)hinge"), ("힌지 각도 읽기", "monitormotion", true, "\(m)hinge (값 없이)"),
        ("탭·스와이프", "remote.hid.digitizer", false, "\(m)tap / swipe"),
        ("1~3손가락 제스처 전송", "remote.universalhidservice", false, "mac-cu 1.21.0+ simulator gesture (서비스 존재; 앱 인식은 별도 확인)"),
        ("키 입력", "remote.hid.keyboard", false, "\(m)type / key"), ("하드웨어 버튼", "remote.hid.button", false, "\(m)button"),
        ("상태 막대", "simulateStatusBar", false, "\(d)simulate statusBar"), ("위치·경로", "simulatelocation", false, "\(d)simulate location"),
        ("스크린샷", "capturescreenshot", false, "\(d)capture screenshot" + (fold ? " --display-unique-id" : "")),
        ("화면 녹화", "screenrecording", false, "\(d)capture screen-record"),
        ("메모리 경고", "sendmemorywarningtoprocess", false, "\(d)process sendMemoryWarning"),
        ("손쉬운 사용(모양)", "customizeappearancesettings", false, "\(d)settings appearance"),
        ("VoiceOver", "voiceover", false, "\(d)settings voiceover"), ("StandBy", "standby", false, "\(d)info standby"),
        ("앱 크기 조절", "resizableappmanagement", false, "\(d)appResize"), ("Watch 페어링", "companiondevicepairing", false, "\(d)pairings"),
    ]
    print("\(device.name) (\(device.runtime)): capability \(caps.count)개, " + (screens == 0 ? "화면 정보 없음(devicectl info displays가 비어 있음)" : "화면 \(screens)개"))
    for (name, cap, needsFold, how) in rows { let ok = (!needsFold || fold) && caps.contains(cap); print("\(ok ? "O" : "-") \(name)\(ok ? ": \(how)" : "")") }
}

func photosCommand(_ options: Options) {
    let device = bootedDevice(options.require("udid"))
    let count = options.int("count", default: 10), width = options.int("width", default: 320), height = options.int("height", default: 320)
    guard (1...2000).contains(count) else { fail("--count는 1~2000입니다.") }
    guard (1...5000).contains(width), (1...5000).contains(height) else { fail("--width·--height는 1~5000입니다.") }
    if count > 100 && !options.flags.contains("yes") { fail("\(count)장은 많습니다. 사용자에게 확인을 받은 뒤 --yes를 붙이세요.") }
    let blur = options.values["blur"].map { Int($0) ?? -1 }
    if let blur, !(1...10).contains(blur) { fail("--blur는 1~10입니다.") }
    let seed = options.values["seed"]
    let common = (options.flags.contains("grayscale") ? [URLQueryItem(name: "grayscale", value: nil)] : []) + (blur.map { [URLQueryItem(name: "blur", value: "\($0)")] } ?? [])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sim-pilot-photos-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    print("[\(device.name)] picsum.photos에서 \(width)×\(height) 사진 \(count)장을 받습니다…")
    let session = URLSession(configuration: .ephemeral), group = DispatchGroup(), limit = DispatchSemaphore(value: 8), lock = NSLock()
    var files: [URL] = [], failures = 0
    for i in 0..<count {
        var comps = URLComponents(string: "https://picsum.photos")!, items = common
        if let seed {
            let n = count == 1 ? seed : "\(seed)-\(i)"
            comps.percentEncodedPath = "/seed/\(n.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "x")/\(width)/\(height)"
        } else { comps.path = "/\(width)/\(height)"; items.append(URLQueryItem(name: "random", value: "\(i)")) }
        comps.queryItems = items.isEmpty ? nil : items
        limit.wait(); group.enter()
        session.dataTask(with: comps.url!) { data, resp, _ in
            defer { limit.signal(); group.leave() }
            let file = folder.appendingPathComponent(String(format: "picsum-%05d.jpg", i))
            let ok = data != nil && (resp as? HTTPURLResponse)?.statusCode == 200 && data!.count > 100 && (try? data!.write(to: file)) != nil
            lock.withLock { if ok { files.append(file) } else { failures += 1 } }
        }.resume()
    }
    group.wait()
    guard !files.isEmpty else { fail("사진을 하나도 받지 못했습니다(네트워크 확인).") }
    files.sort { $0.path < $1.path }
    var added = 0
    for start in stride(from: 0, to: files.count, by: 50) {
        let batch = Array(files[start..<min(start + 50, files.count)])
        let res = run(["simctl", "addmedia", device.udid] + batch.map(\.path))
        guard res.status == 0 else { fail("addmedia 실패(\(added)장 넣은 뒤): \(res.error)") }
        added += batch.count
    }
    print("\(device.name) 사진 앱에 \(added)장을 넣었습니다\(failures > 0 ? " (다운로드 실패 \(failures)장)" : "").")
}

let arguments = CommandLine.arguments
guard arguments.count > 1 else {
    print("sim-pilot \(version)\n  devices | schemes | launch | logs | console | photos | caps | status | claim | release | claims | request | decline | requests\n  sessions | budget | acquire | --version\n자세한 사용법은 simulator-pilot 스킬 문서를 보세요.")
    exit(0)
}
let cmd = arguments[1]
let options = Options(arguments.dropFirst(2), flags: ["build", "reinstall", "debug", "grayscale", "yes", "allow-real", "force", "would-boot"])
if !["--version", "version"].contains(cmd) {
    store.sessions(seen: me, via: "sim-pilot")
    if !["budget", "requests", "decline", "release"].contains(cmd) {
        let state = store.state()
        for req in state.requests where req.declined.isEmpty && (state.claims[req.udid].map(me.owns) ?? false) {
            warn("요청: \(req.label) 세션이 이 세션이 쓰는 기기 \(req.udid)를 기다립니다. 다 썼으면 sim-pilot release --udid \(req.udid) "
                 + "(바로 넘기려면 --to \(req.from.session)), 계속 써야 하면 sim-pilot decline --udid \(req.udid) --note \"<언제까지>\".")
        }
    }
}

switch cmd {
case "--version", "version": print(version)
case "devices":
    let live = liveBootedState()
    printJSON(live.devices.map { deviceRow($0, claims: live.claims, requests: live.requests) })
case "status":
    let live = liveBootedState()
    printJSON(live.devices.map { d in
        let screens = (devicectlResult(d.udid, ["info", "displays"])?["displays"] as? [[String: Any]] ?? [])
            .filter { ($0["type"] as? [String: Any])?["integrated"] != nil }
        let on = screens.count > 1 ? screens.first { $0["active"] as? Bool == true } : screens.first
        var extra: [String: Any] = ["screens": screens.count]
        if let on { extra["screen"] = on["name"] as? String ?? "?"; extra["orientation"] = on["currentOrientation"] as? String ?? "" }
        return deviceRow(d, claims: live.claims, requests: live.requests, extra: extra)
    })
case "claims":
    let live = liveBootedState()
    printJSON(live.claims.sorted { $0.key < $1.key }.map { id, c in
        claimRow(c, live.requests.filter { $0.udid == id }).merging(
            ["udid": id, "name": live.names[id] ?? "?", "by": c.by, "note": c.note, "lastUsed": c.lastUsed]) { _, new in new }
    })
case "requests":
    let live = liveBootedState()
    printJSON(["incoming": live.requests.filter { live.claims[$0.udid].map(me.owns) ?? false }.map { requestJSON($0, live.claims, live.names) },
               "outgoing": live.requests.filter { $0.from.isSame(me) }.map { requestJSON($0, live.claims, live.names) }])
case "schemes":
    let d = bootedDevice(options.require("udid")), root = options.values["project-root"] ?? FileManager.default.currentDirectoryPath
    printJSON(schemes.map { s -> [String: String] in
        ["scheme": s.name, "bundle_id": s.bundle, "status": isInstalled(d.udid, s.bundle) ? "installed" : (builtApp(s.name, bundle: s.bundle, root: root) != nil ? "built" : "needs_build")]
    })
case "launch":
    let d = bootedDevice(options.require("udid")), (scheme, bundle) = target(options)
    ensureInstalled(d, scheme: scheme, bundle: bundle, options: options)
    run(["simctl", "terminate", d.udid, bundle])
    let launched = run(["simctl", "launch", d.udid, bundle])
    guard launched.status == 0 else { fail("실행이 실패했습니다: \(launched.error)") }
    print("[\(d.name)] \(bundle) 실행: \(launched.output.trimmingCharacters(in: .whitespacesAndNewlines))")
case "logs", "console":
    let d = bootedDevice(options.require("udid")), (scheme, bundle) = target(options)
    let secs = options.int("seconds", default: 30), span = secs > 0 ? "\(secs)초" : "중단할 때까지"
    if cmd == "console" {
        ensureInstalled(d, scheme: scheme, bundle: bundle, options: options); run(["simctl", "terminate", d.udid, bundle])
        print("[\(d.name)] \(bundle) 다시 실행, 콘솔 \(span) (끝나면 앱을 종료합니다)\n---")
        stream(["simctl", "launch", "--console-pty", d.udid, bundle], filter: options.values["filter"], seconds: secs,
               env: ["SIMCTL_CHILD_OS_ACTIVITY_DT_MODE": "YES"]) { run(["simctl", "terminate", d.udid, bundle]) }
    } else {
        let c = run(["simctl", "get_app_container", d.udid, bundle, "app"])
        guard c.status == 0, let proc = readPlist(URL(fileURLWithPath: c.output.trimmingCharacters(in: .whitespacesAndNewlines)).appendingPathComponent("Info.plist"))?["CFBundleExecutable"] as? String else {
            fail("\(bundle)이 \(d.name)에 설치돼 있지 않습니다. 먼저 launch 하세요.")
        }
        print("[\(d.name)] \(proc) os_log \(span)\(options.values["filter"].map { ", 필터 \"\($0)\"" } ?? "")\n---")
        let args = ["simctl", "spawn", d.udid, "log", "stream", "--style", "compact", "--predicate", "process == \"\(proc)\""] + (options.flags.contains("debug") ? ["--level", "debug"] : [])
        stream(args, filter: options.values["filter"], seconds: secs)
    }
case "claim":
    let d = bootedDevice(options.require("udid")), udid = d.udid.uppercased()
    let other: DeviceClaim? = store.update(booted: bootedUDIDs()) { claims, _ in
        if let held = claims[udid], !me.owns(held), !options.flags.contains("force") { return held }
        upsertClaim(&claims, udid: udid, note: options.values["note"]); return nil
    }
    if let other { fail("\(d.name)는 다른 세션이 쓰는 중입니다(\(other.label), \(other.since)부터). 기다리려면 sim-pilot request --udid \(udid) --note \"<이유>\"로 요청을 남기고, 사용자가 함께 써도 된다고 하면 --force를 붙입니다.") }
    print("\(d.name)를 이 세션(\(me.label))이 쓴다고 기록했습니다. 끝나면 sim-pilot release --udid \(d.udid)")
case "release":
    let udid = options.require("udid").uppercased(), to = options.values["to"]
    let res: (ok: String?, err: String?) = store.update(booted: bootedUDIDs()) { claims, reqs in
        guard let claim = claims[udid] else { return ("기록이 없습니다.", nil) }
        guard me.owns(claim) || options.flags.contains("force") else { return (nil, "다른 세션의 기록입니다(\(claim.label)). 지우려면 사용자에게 묻고 --force를 붙입니다.") }
        let waiting = reqs.filter { $0.udid == udid && $0.declined.isEmpty }
        if let to {
            let matches = waiting.filter { $0.from.session == to || $0.from.session.hasPrefix(to) }
            guard matches.count == 1 else { return (nil, "그 세션이 남긴 요청이 없습니다(--to \(to)). sim-pilot requests로 기다리는 세션을 확인하세요.") }
            claims[udid] = DeviceClaim(identity: matches[0].from, note: matches[0].note, auto: false, now: Date())
            return ("기기를 \(matches[0].label)에 넘겼습니다. 이 세션은 이제 이 기기를 바꾸지 않습니다.", nil)
        }
        claims[udid] = nil
        return ("기록을 지웠습니다." + (waiting.isEmpty ? "" : " 기다리던 세션: " + waiting.map(\.label).joined(separator: ", ")), nil)
    }
    if let err = res.err { fail(err) }; print(res.ok!)
case "request":
    let d = bootedDevice(options.require("udid")), udid = d.udid.uppercased()
    let holder: DeviceClaim? = store.update(booted: bootedUDIDs()) { claims, reqs in
        guard let claim = claims[udid], !me.owns(claim) else { return claims[udid] }
        reqs.removeAll { $0.udid == udid && $0.from.isSame(me) }
        reqs.append(DeviceRequest(udid: udid, from: me, note: options.values["note"] ?? "", now: Date())); return claim
    }
    guard let holder else {
        printJSON(["requested": false, "reason": "free", "udid": udid, "name": d.name])
        warn("\(d.name)는 쓰는 세션이 없습니다. sim-pilot acquire --udid \(udid) --note \"<할 일>\"로 바로 쓰면 됩니다."); break
    }
    guard !me.owns(holder) else { printJSON(["requested": false, "reason": "mine", "udid": udid, "name": d.name]); break }
    printJSON(["requested": true, "udid": udid, "name": d.name, "holder": holderJSON(holder)])
    warn("요청을 남겼습니다. \(holder.who) 세션의 다음 sim-pilot·mac-cu 호출에 보입니다. 놓을 때까지 기다리려면 sim-pilot acquire --udid \(udid) --wait <초>, 답은 sim-pilot requests로 봅니다.")
case "decline":
    let udid = options.require("udid").uppercased(), from = options.values["from"], answer = options.values["note"] ?? "지금은 넘겨줄 수 없습니다"
    let res: (holder: DeviceClaim?, count: Int) = store.update(booted: bootedUDIDs()) { claims, reqs in
        guard let claim = claims[udid], me.owns(claim) || options.flags.contains("force") else { return (claims[udid], -1) }
        var count = 0
        for i in reqs.indices where reqs[i].udid == udid && reqs[i].declined.isEmpty {
            if let from, reqs[i].from.session != from, !reqs[i].from.session.hasPrefix(from) { continue }
            reqs[i].declined = answer; count += 1
        }
        return (claim, count)
    }
    if res.count < 0 { fail(res.holder.map { "다른 세션의 기기입니다(\($0.label)). 요청은 기기를 쓰는 세션이 답합니다." } ?? "이 기기에는 사용 기록이 없습니다.") }
    print(res.count == 0 ? "답할 요청이 없습니다." : "요청 \(res.count)건을 거절했습니다: \(answer)")
case "sessions":
    let live = liveBootedState(); var sessions = store.sessions()
    for c in live.claims.values where !sessions.values.contains(where: { $0["session"] as? String == c.by || ($0["pid"] as? NSNumber)?.int32Value == c.pid }) {
        sessions[c.by] = ["agent": c.agent.isEmpty ? "?" : c.agent, "session": c.by, "project": c.project,
                          "thread": c.thread, "pid": Int(c.pid), "via": ["sim-pilot"], "firstSeen": c.since, "lastSeen": c.lastUsed]
    }
    printJSON(sessions.values.sorted { ($0["lastSeen"] as? String ?? "") > ($1["lastSeen"] as? String ?? "") }.map { s -> [String: Any] in
        var row = s; let who = AgentIdentity(json: s) ?? AgentIdentity(agent: "?", session: s["session"] as? String ?? "", pid: 0)
        row["mine"] = who.isSame(me)
        row["devices"] = live.claims.filter { who.owns($0.value) }.sorted { $0.key < $1.key }.map { id, c -> [String: Any] in
            ["udid": id, "name": live.names[id] ?? "?", "note": c.note, "since": c.since, "lastUsed": c.lastUsed, "auto": c.auto]
        }
        row["waitingFor"] = live.requests.filter { $0.from.isSame(who) && $0.declined.isEmpty }.map(\.udid)
        return row
    })
case "budget":
    let state = budgetState(); var json = state.json
    guard options.flags.contains("would-boot") else { printJSON(json); break }
    let udid = options.values["udid"]?.uppercased(), known = udid.flatMap { id in state.all.first { $0.device.udid == id } }
    if let set = options.values["set"], set != "default", set != "previews" { fail("--set은 default 또는 previews입니다: \(set)") }
    let previews = options.values["set"].map { $0 == "previews" } ?? known?.device.previews ?? false
    let alreadyBooted = known?.booted == true, allowed = alreadyBooted || state.count.fits(state.limits, previews: previews)
    let reason = alreadyBooted ? "이미 켜져 있는 기기입니다." : allowed ? "자리가 있습니다." :
        "켜진 시뮬레이터가 \(state.count.total)대(기본 세트 \(state.count.defaultSet)대)이고 제한은 \(state.limits.total)대(기본 세트 \(state.limits.defaultSet)대)입니다. owned가 false인 켜진 기기를 그대로 쓰거나, 쓰는 세션이 끝나기를 기다리거나, 사용자에게 알립니다."
    var would: [String: Any] = ["set": previews ? "previews" : "default", "alreadyBooted": alreadyBooted, "allowed": allowed, "reason": reason]
    if let udid { would["udid"] = udid }
    json["wouldBoot"] = would; printJSON(json)
    if !allowed { exit(exitBudgetFull) }
case "photos": photosCommand(options)
case "caps": capsCommand(options)
case "acquire": acquireCommand(options)
default: fail("알 수 없는 명령: \(cmd)")
}
