// Foundation-only simulator budget core (mirrored in sim-pilot.swift; checked by test_simulator_budget_core.py).
import Foundation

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

func bootedPreviewSimulators(_ processes: [BudgetProcess]) -> [BudgetSimulator] {
    let marker = "/Previews/Simulator Devices/", prefix = "launchd_sim "
    return processes.compactMap { p -> BudgetSimulator? in
        guard p.command.hasPrefix(prefix) else { return nil }
        let path = String(p.command.dropFirst(prefix.count))
        guard let start = path.range(of: marker), let udid = path[start.upperBound...].split(separator: "/").first.map(String.init),
              UUID(uuidString: udid) != nil else { return nil }
        let plist = (try? Data(contentsOf: URL(fileURLWithPath: String(path[..<start.upperBound]) + udid + "/device.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        let rt = (plist?["runtime"] as? String)?.components(separatedBy: "SimRuntime.").last?
            .replacingOccurrences(of: "-", with: ".").replacingOccurrences(of: "iOS.", with: "iOS ") ?? ""
        return BudgetSimulator(udid: udid.uppercased(), name: plist?["name"] as? String ?? "Previews", runtime: rt, previews: true)
    }.sorted { $0.udid < $1.udid }
}
