// Daemon monitor for booted simulator count vs SimulatorBudget limits; warns and optionally shuts down idle unowned devices.
import AppKit
import UserNotifications

struct SimulatorBudgetSnapshot {
    var config = SimulatorBudgetConfig()
    var limits = simulatorBudgetLimits(SimulatorBudgetConfig(), memoryBytes: ProcessInfo.processInfo.physicalMemory, freeDiskBytes: nil)
    var devices: [BudgetSimulator] = [], owners: [String: [SimulatorOwner]] = [:]
    var idleSince: [String: Date] = [:], apps: [String: Set<Int32>] = [:]
    var count: SimulatorBudgetCount { SimulatorBudgetCount(devices) }
    var isOver: Bool { count.isOver(limits) }
    var unowned: [BudgetSimulator] { devices.filter { !$0.previews && owners[$0.udid, default: []].isEmpty } }
    var summary: String {
        guard !devices.isEmpty else { return "부팅된 시뮬레이터 없음 · 제한 \(limits.total)대" }
        let over = max(count.total - limits.total, count.defaultSet - limits.defaultSet, 0)
        return "시뮬레이터 \(count.total)대 · 제한 \(limits.total)대(\(limits.automatic ? "자동" : "직접 설정"))\(over > 0 ? " · \(over)대 초과" : "")"
    }
}

final class SimulatorBudgetWatch: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SimulatorBudgetWatch()
    private let queue = DispatchQueue(label: "mac-cu.simulator-budget", qos: .utility, autoreleaseFrequency: .workItem), lock = NSLock()
    private var latest = SimulatorBudgetSnapshot(), events: [String] = [], timer: DispatchSourceTimer?
    private var warnedOver = false, askedNotifications = false
    var onChange: (() -> Void)?
    var snapshot: SimulatorBudgetSnapshot { lock.withLock { latest } }
    var recentEvents: [String] { lock.withLock { events } }

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 60, leeway: .seconds(5))
        t.setEventHandler { [weak self] in self?.tick() }; t.resume(); timer = t
    }
    func refresh() { queue.async { [weak self] in self?.tick() } }
    func update(_ change: (inout SimulatorBudgetConfig) -> Void) {
        var config = SimulatorBudgetConfig.load(); change(&config)
        do { try config.save() } catch { NSLog("mac-cu: could not write the simulator limit: \(error.localizedDescription)") }
        refresh()
    }
    private func read(previous: SimulatorBudgetSnapshot) -> SimulatorBudgetSnapshot {
        var next = SimulatorBudgetSnapshot()
        next.config = .load(); next.limits = currentSimulatorBudgetLimits(next.config)
        let procs = readBudgetProcesses()
        let booted = ((try? simulatorDevices()) ?? []).filter(isBooted).map { dev -> BudgetSimulator in
            let id = udid(of: dev).uppercased(), rt = (dev.value(forKey: "runtime") as? NSObject)?.value(forKey: "name") as? String ?? ""
            return BudgetSimulator(udid: id, name: dev.value(forKey: "name") as? String ?? id, runtime: rt, previews: false)
        }
        next.devices = booted.sorted { ($0.name, $0.udid) < ($1.name, $1.udid) } + bootedPreviewSimulators(procs)
        let use = simulatorProcessUse(udids: next.devices.map(\.udid), processes: procs, ignoring: [getpid()])
        let agents = readAgentDeviceOwners(), claims = CollaborationStore.standard.state().claims
        let (windows, userActive): (Set<String>, Bool) = DispatchQueue.main.sync {
            (Set(simulatorWindows.keys.map { $0.uppercased() }),
             NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.iphonesimulator")
        }
        for d in next.devices {
            var owners = (use[d.udid]?.owners ?? []) + (agents.owners[d.udid] ?? [])
            if let c = claims[d.udid] { owners.append(SimulatorOwner(kind: c.auto ? "mac-cu" : "sim-pilot", by: c.label, pid: c.pid)) }
            if windows.contains(d.udid) { owners.append(SimulatorOwner(kind: "lcd-window", by: "mac-cu", pid: getpid())) }
            if agents.unreadable > 0, !d.previews { owners.append(SimulatorOwner(kind: "agent-device", by: "읽지 못한 기록", pid: 0)) }
            next.owners[d.udid] = owners; next.apps[d.udid] = use[d.udid]?.apps ?? []
        }
        next.idleSince = simulatorIdleSince(previous: previous.idleSince, previousApps: previous.apps, devices: next.devices,
                                            owners: next.owners, apps: next.apps, userActive: userActive, now: Date())
        return next
    }
    private func tick() {
        var next = read(previous: snapshot)
        let candidates = simulatorShutdownCandidates(devices: next.devices, owners: next.owners, idleSince: next.idleSince,
                                                     limits: next.limits, config: next.config, now: Date())
        if !candidates.isEmpty {
            let reason = "제한 \(next.limits.total)대(기본 세트 \(next.limits.defaultSet)대)를 넘었고 \(next.config.idleMinutes)분 동안 쓰는 곳이 없었습니다"
            if shutDown(candidates, reason: reason, after: next) { next = read(previous: next) }
        }
        lock.withLock { latest = next }
        if next.isOver, !warnedOver {
            let busy = next.devices.map { "\($0.name)\($0.previews ? "(Previews)" : ""): \(next.owners[$0.udid, default: []].first?.by ?? "쓰는 곳 없음")" }
            notify(title: "시뮬레이터가 제한보다 많이 켜져 있습니다", body: next.summary + "\n" + busy.joined(separator: "\n"))
        }
        warnedOver = next.isOver
        DispatchQueue.main.async { self.onChange?() }
    }
    private func shutDown(_ devices: [BudgetSimulator], reason: String, after snap: SimulatorBudgetSnapshot) -> Bool {
        let fresh = read(previous: snap); var stopped = false
        for d in devices where fresh.devices.contains(d) && fresh.owners[d.udid, default: []].isEmpty && !d.previews {
            let res = shell("/usr/bin/xcrun", ["simctl", "shutdown", d.udid], timeout: 60)
            let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            if res.status == 0 {
                stopped = true; record("\(time) \(d.name) 종료: \(reason)")
                notify(title: "\(d.name) 시뮬레이터를 종료했습니다", body: "\(reason). 기기와 그 안의 데이터는 그대로이고, 다시 켜면 됩니다.")
            } else { record("\(time) \(d.name) 종료 실패: \(res.output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))") }
        }
        return stopped
    }
    func shutDownUnowned() {
        queue.async { [weak self] in
            guard let self else { return }
            let cur = self.read(previous: self.snapshot)
            _ = self.shutDown(cur.unowned, reason: "메뉴에서 쓰는 곳 없는 기기 종료를 골랐습니다", after: cur)
            self.tick()
        }
    }
    private func record(_ event: String) {
        lock.withLock { events.insert(event, at: 0); events = Array(events.prefix(5)) }
        NSLog("mac-cu simulator budget: \(event)")
    }
    func notify(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let send = {
            let content = UNMutableNotificationContent(); content.title = title; content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        let shouldAsk = lock.withLock {
            if askedNotifications { return false }
            askedNotifications = true
            return true
        }
        guard shouldAsk else { send(); return }
        center.delegate = self
        center.requestAuthorization(options: [.alert]) { _, _ in send() }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
