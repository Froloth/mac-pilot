import AppKit

struct SimulatorStatus: Equatable {
    let name, udid, runtime, screen, user, since: String
    var line: String {
        [name, runtime, screen.isEmpty ? nil : "화면 \(screen)", user.isEmpty ? "사용 기록 없음" : "사용: \(user)"]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
func simulatorClaims(explicitOnly: Bool = false) -> [String: (String, String)] {
    CollaborationStore.standard.state().claims.filter { !explicitOnly || !$0.value.auto }.mapValues { ($0.label, $0.since) }
}
func collectSimulatorStatus() -> [SimulatorStatus] {
    guard let devices = try? simulatorDevices().filter(isBooted) else { return [] }
    let claims = simulatorClaims()
    return devices.map { dev in
        let id = udid(of: dev), integrated = integratedSimulatorDisplays(displays(of: id) ?? [])
        let on = integrated.count > 1 ? integrated.first { $0["active"] as? Bool == true } : integrated.first
        let screen = on.map { "\($0["name"] as? String ?? "?") \($0["currentOrientation"] as? String ?? "")" } ?? ""
        let rt = (dev.value(forKey: "runtime") as? NSObject)?.value(forKey: "name") as? String ?? ""
        return SimulatorStatus(name: dev.value(forKey: "name") as? String ?? id, udid: id, runtime: rt,
                               screen: integrated.count > 1 ? "\(screen) (화면 \(integrated.count)개)" : screen,
                               user: claims[id]?.0 ?? "", since: claims[id]?.1 ?? "")
    }.sorted { $0.name < $1.name }
}

final class SimulatorStatusBoard {
    static let shared = SimulatorStatusBoard(), idleInterval: TimeInterval = 60
    private let lock = NSLock(), queue = DispatchQueue(label: "mac-cu.simulator-status", qos: .utility, autoreleaseFrequency: .workItem)
    private var latest: [SimulatorStatus] = [], updated = Date.distantPast, lastRead: TimeInterval = -.infinity, timer: DispatchSourceTimer?
    var onChange: (() -> Void)?, isShown: () -> Bool = { true }
    var statuses: [SimulatorStatus] { lock.withLock { latest } }
    var updatedAt: Date { lock.withLock { updated } }
    static func shouldRead(shown: Bool, sinceLastRead: TimeInterval) -> Bool { shown || sinceLastRead >= idleInterval }
    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 5, leeway: .seconds(1))
        t.setEventHandler { [weak self] in self?.tick(force: false) }; t.resume(); timer = t
    }
    func refresh() { queue.async { [weak self] in self?.tick(force: true) } }
    private func tick(force: Bool) {
        let shown = DispatchQueue.main.sync { isShown() }, now = ProcessInfo.processInfo.systemUptime
        guard force || Self.shouldRead(shown: shown, sinceLastRead: now - lastRead) else { return }
        lastRead = now
        let read = collectSimulatorStatus()
        let changed = lock.withLock { let diff = read != latest; latest = read; updated = Date(); return diff }
        if changed || shown { DispatchQueue.main.async { self.onChange?() } }
    }
}

final class SimulatorStatusWindow: NSObject {
    static let shared = SimulatorStatusWindow()
    private var panel: NSPanel?, textView: NSTextView?
    var isVisible: Bool { panel?.isVisible == true }
    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 320),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
            p.title = "시뮬레이터 상태 (mac-cu)"; p.isFloatingPanel = true; p.hidesOnDeactivate = false
            let scroll = NSTextView.scrollableTextView(), tv = scroll.documentView as! NSTextView
            tv.isEditable = false; tv.setAccessibilityLabel("시뮬레이터 상태와 마지막 확인 시각")
            tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular); tv.textContainerInset = NSSize(width: 8, height: 8)
            p.contentView = scroll; p.center(); panel = p; textView = tv
        }
        panel?.orderFrontRegardless(); redraw(); SimulatorStatusBoard.shared.refresh()
    }
    func redraw() {
        guard let panel, panel.isVisible, let textView else { return }
        let board = SimulatorStatusBoard.shared
        guard board.updatedAt != .distantPast else { textView.string = "시뮬레이터 상태를 읽는 중…"; return }
        let time = DateFormatter.localizedString(from: board.updatedAt, dateStyle: .none, timeStyle: .medium)
        let rows = board.statuses.map { s in
            "\(s.name)  \(s.runtime)\n  \(s.screen.isEmpty ? "화면 정보 없음" : "켜진 화면: \(s.screen)")\n  " +
                (s.user.isEmpty ? "사용 기록 없음 (sim-pilot claim으로 기록)" : "사용 중: \(s.user)\(s.since.isEmpty ? "" : " · \(s.since)부터")") + "\n  \(s.udid)"
        }
        textView.string = (rows.isEmpty ? "부팅된 시뮬레이터가 없습니다." : rows.joined(separator: "\n\n")) +
            "\n\n\(time)에 읽음 · 이 창이 열려 있는 동안 5초마다 새로 읽습니다. 다른 세션이 쓰는 기기는 끄거나 접기 전에 그 세션에 물어보세요."
    }
}
