// Menu bar simulator launcher: caches available simulators grouped by runtime, boots in background, opens/focuses LCD.
import Foundation

struct SimulatorMenuGroup { let runtimeID, title: String; let devices: [PreparedSimulatorDevice] }

final class SimulatorMenuLauncher {
    typealias BackendFactory = SimulatorBackendFactory
    typealias OpenLCD = SimulatorOpenLCD
    struct ActiveLaunch { let id, name: String; let task: SimulatorPreparationTask }
    static let minimumRefreshInterval: TimeInterval = 10

    private let runner: SimulatorPreparationRunner
    private let isLCDOpen: (String) -> Bool, focusLCD: (String) -> Void, notify: (String, String) -> Void, refreshBoards: () -> Void
    private let queue = DispatchQueue(label: "mac-cu.simulator-menu-launcher", qos: .utility, autoreleaseFrequency: .workItem)
    private(set) var inventory: SimulatorPreparationInventory = .empty, hasLoaded = false, isRefreshing = false
    private(set) var lastRefreshError: String?, activeLaunch: ActiveLaunch?, lastLaunchError: String?
    private var lastRefreshUptime: TimeInterval = -.infinity
    var onStateChange: ((Bool) -> Void)?

    init(backendFactory: @escaping BackendFactory, claims: @escaping () -> [String: String],
         openLCD: @escaping OpenLCD, isLCDOpen: @escaping (String) -> Bool, focusLCD: @escaping (String) -> Void,
         notify: @escaping (String, String) -> Void = { _, _ in }, refreshBoards: @escaping () -> Void = {}) {
        self.runner = SimulatorPreparationRunner(backendFactory: backendFactory, claims: claims, openLCD: openLCD)
        (self.isLCDOpen, self.focusLCD, self.notify, self.refreshBoards) = (isLCDOpen, focusLCD, notify, refreshBoards)
    }

    static func groups(from inventory: SimulatorPreparationInventory) -> [SimulatorMenuGroup] {
        let available = inventory.devices.filter(\.available)
        guard !available.isEmpty else { return [] }
        let grouped = Dictionary(grouping: available, by: \.runtimeID), known = inventory.runtimes.filter { grouped[$0.id] != nil }
        let nameCounts = Dictionary(grouping: known, by: \.name).mapValues(\.count)
        let buildCounts = Dictionary(grouping: known, by: { "\($0.name)|\($0.build)" }).mapValues(\.count)
        let suffix: (String) -> String = { $0.components(separatedBy: ".SimRuntime.").last ?? $0 }
        let knownGroups = known.map { rt in
            let title = (nameCounts[rt.name] ?? 0) <= 1 ? rt.name
                : (!rt.build.isEmpty && (buildCounts["\(rt.name)|\(rt.build)"] ?? 0) <= 1) ? "\(rt.name) (\(rt.build))" : "\(rt.name) · \(suffix(rt.id))"
            return SimulatorMenuGroup(runtimeID: rt.id, title: title, devices: grouped[rt.id] ?? [])
        }
        let knownIDs = Set(known.map(\.id))
        let unknown = grouped.keys.filter { !knownIDs.contains($0) }.sorted().map { SimulatorMenuGroup(runtimeID: $0, title: suffix($0), devices: grouped[$0] ?? []) }
        return knownGroups + unknown
    }
    static func deviceMenuTitle(_ d: PreparedSimulatorDevice, openLCD: Bool, launching: Bool, claim: String?) -> String {
        if launching { return "\(d.name) · 실행 중…" }
        if let claim { return "\(d.name) · 사용 중(\(claim))" }
        if openLCD { return "\(d.name) · LCD 열림" }
        if d.booted { return "\(d.name) · 실행 중" }
        return d.state == "Booting" ? "\(d.name) · 부팅 중" : d.name
    }
    static func canLaunch(_ d: PreparedSimulatorDevice, openLCD: Bool, launching: Bool, claim: String?, busy: Bool) -> Bool {
        openLCD || (!busy && !launching && d.canStart && claim == nil)
    }

    func refreshInventory(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !isRefreshing, force || !hasLoaded || now - lastRefreshUptime >= Self.minimumRefreshInterval else { return }
        isRefreshing = true; lastRefreshUptime = now
        runner.runAsync(on: queue, work: { backend, _ in try backend.inventory() }) { [weak self] result in
            guard let self else { return }
            let initial = !self.hasLoaded; self.isRefreshing = false
            switch result {
            case .success(let inv): (self.inventory, self.hasLoaded, self.lastRefreshError) = (inv, true, nil)
            case .failure(let err): self.lastRefreshError = SimulatorPreparationRunner.compactError(err.localizedDescription)
            }
            self.onStateChange?(initial && self.hasLoaded)
        }
    }
    func launch(deviceID: String, deviceName: String) {
        if isLCDOpen(deviceID) { focusLCD(deviceID); return }
        guard activeLaunch == nil else { return }
        if let owner = runner.claims()[deviceID] {
            let msg = "\(deviceName): 다른 세션(\(owner))이 사용 중입니다."
            lastLaunchError = msg; notify("시뮬레이터를 실행할 수 없습니다", msg); onStateChange?(false); return
        }
        let task = SimulatorPreparationTask(), runner = self.runner
        activeLaunch = ActiveLaunch(id: deviceID, name: deviceName, task: task); lastLaunchError = nil; onStateChange?(false)
        runner.runAsync(on: queue, task: task, work: { try runner.bootAndOpenLCD(deviceID, task: $1, backend: $0) }) { [weak self] result in
            guard let self, self.activeLaunch?.task === task else { return }
            self.activeLaunch = nil
            switch result {
            case .success(let updated):
                (self.inventory, self.hasLoaded, self.lastRefreshError, self.lastLaunchError) = (updated, true, nil, nil)
                self.lastRefreshUptime = ProcessInfo.processInfo.systemUptime
            case .failure(let err):
                if task.isCancelled || (err as? SimulatorPreparationError)?.kind == .cancelled { self.lastLaunchError = nil }
                else {
                    let summary = SimulatorPreparationRunner.compactError(err.localizedDescription)
                    self.lastLaunchError = "\(deviceName): \(summary)"; self.notify("\(deviceName) 시뮬레이터 실행 실패", summary)
                }
            }
            self.refreshBoards(); self.onStateChange?(false)
        }
    }
    func cancelLaunch() { activeLaunch?.task.cancel() }
}
