import AppKit

enum SimulatorSettingUpdate { case reading, applying(String), finished(actual: String?, error: String?) }
struct SimulatorSettingState {
    var confirmed: String?, requested: String?, pending = false, error: String?
    mutating func receive(_ update: SimulatorSettingUpdate) {
        switch update {
        case .reading: (pending, requested, error) = (true, nil, nil)
        case .applying(let v): (pending, requested, error) = (true, v, nil)
        case .finished(let actual, let fail):
            (pending, error) = (false, fail)
            if let actual { confirmed = actual }
            if fail == nil { requested = nil }
        }
    }
}

/// One instance owns only commands it starts for one exact simulator UDID.
final class SimulatorHostActions: NSObject {
    var onState: (String, Bool) -> Void = { _, _ in }, onRecording: (Bool, String) -> Void = { _, _ in }
    var onSetting: (String, SimulatorSettingUpdate) -> Void = { _, _ in }, onBusy: (Bool) -> Void = { _ in }
    private final class Recording {
        let process: Process; var started = false, stopping = false, timedOut = false
        init(_ p: Process) { process = p }
    }
    private let deviceID: String, executable: URL, timeout: TimeInterval
    private let queue = DispatchQueue(label: "mac-cu.simulator-host-actions", autoreleaseFrequency: .workItem)
    private var settingsActive = false, acceptingUI = true, closed = false, recordingAdmission = false
    private var savePanel: NSSavePanel?, finite: Process?, recording: Recording?

    init(deviceID: String, executable: URL = URL(fileURLWithPath: "/usr/bin/xcrun"), timeout: TimeInterval = 15) {
        self.deviceID = deviceID; self.executable = executable; self.timeout = timeout; super.init()
    }
    private var hasValidDevice: Bool { UUID(uuidString: deviceID) != nil }
    private func isValidDisplay(_ d: String) -> Bool {
        !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !d.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    private func onMain(_ body: @escaping (SimulatorHostActions) -> Void) {
        DispatchQueue.main.async { [weak self] in if let self { body(self) } }
    }
    private func state(_ msg: String, _ err: Bool = false) { onMain { if $0.acceptingUI { $0.onState(msg, err) } } }
    private func recordState(_ active: Bool, _ msg: String) {
        onMain { if !active { $0.recordingAdmission = false }; $0.onRecording(active, msg) }
    }
    private func setting(_ opt: String, _ upd: SimulatorSettingUpdate, done: Bool = false, msg: String? = nil, err: Bool = false) {
        onMain {
            guard $0.acceptingUI else { return }; $0.onSetting(opt, upd)
            if done { $0.settingsActive = false; $0.onBusy(false) }
            if let msg { $0.onState(msg, err) }
        }
    }
    private static let sizeSteps: Set<String> = ["increment", "decrement"]
    private static let uiChoices: [String: Set<String>] = [
        "appearance": ["light", "dark"], "increase_contrast": ["enabled", "disabled"],
        "content_size": Set(["extra-small", "small", "medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large"]
            + ["medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large"].map { "accessibility-\($0)" }),
    ]
    static func confirmedValue(_ text: String, option: String) -> String? {
        let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (uiChoices[option] ?? uiChoices["content_size"]!).contains(v) ? v : nil
    }

    func readEnvironment() {
        guard acceptingUI, !settingsActive, hasValidDevice else { return }
        settingsActive = true; onBusy(true)
        let options = ["appearance", "increase_contrast", "content_size"]
        options.forEach { onSetting($0, .reading) }
        func step(_ i: Int) {
            guard !closed else { return }
            let opt = options[i]
            finiteCommand(["ui", deviceID, opt]) { result in
                let actual = (try? result.get()).flatMap { Self.confirmedValue($0, option: opt) }
                let err: String? = if case .failure(let e) = result { e.localizedDescription }
                    else { actual == nil ? "이 설정을 확인할 수 없습니다" : nil }
                self.setting(opt, .finished(actual: actual, error: err), done: i == options.count - 1)
                if i + 1 < options.count { step(i + 1) }
            }
        }
        queue.async { step(0) }
    }

    func run(option: String, value: String) {
        guard acceptingUI, !settingsActive else { return }
        guard hasValidDevice else { return state("정확한 기기 UDID가 필요합니다.", true) }
        let args: [String], ui: Bool
        switch option {
        case let opt where Self.uiChoices[opt]?.contains(value) == true || (opt == "content_size" && Self.sizeSteps.contains(value)):
            (args, ui) = (["ui", deviceID, option, value], true)
        case "location":
            let parts = value.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
                  lat.isFinite, lon.isFinite, (-90...90).contains(lat), (-180...180).contains(lon) else {
                return state("위도와 경도를 유효한 lat,lon 형식으로 입력하세요.", true)
            }
            (args, ui) = (["location", deviceID, "set", "\(lat),\(lon)"], false)
        case "location-clear": (args, ui) = (["location", deviceID, "clear"], false)
        default: return state("지원하지 않는 설정 또는 값입니다.", true)
        }
        settingsActive = true; onBusy(true); onSetting(option, .applying(value))
        func done(_ msg: String, actual: String? = nil, err: String? = nil, _ bad: Bool = false) {
            setting(option, .finished(actual: actual, error: err), done: true, msg: msg, err: bad)
        }
        queue.async { [self] in
            guard !closed else { return }
            guard finite == nil else { return state("다른 설정을 적용하고 있습니다.", true) }
            state("설정을 적용하는 중…")
            finiteCommand(args) { result in
                if case .failure(let e) = result { return done(e.localizedDescription, err: e.localizedDescription, true) }
                guard ui else { return done("위치 명령을 보냈습니다. 기기의 위치 반영 여부는 확인되지 않았습니다.") }
                self.finiteCommand(["ui", self.deviceID, option]) { readback in
                    if case .failure(let e) = readback {
                        return done("설정을 보냈지만 확인하지 못했습니다: \(e.localizedDescription)",
                                    err: "적용 후 확인 실패: \(e.localizedDescription)", true)
                    }
                    let actual = (try? readback.get()).flatMap { Self.confirmedValue($0, option: option) }
                    let fail = actual == nil ? "설정값을 확인할 수 없습니다"
                        : !Self.sizeSteps.contains(value) && actual != value ? "요청값과 확인값이 다릅니다" : nil
                    done(fail ?? "\(option): \(actual ?? "미확인")", actual: actual, err: fail, fail != nil)
                }
            }
        }
    }

    @discardableResult
    private func after(_ delay: TimeInterval, for p: Process, _ body: @escaping (SimulatorHostActions, Process) -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem { [weak self, weak p] in if let self, let p { body(self, p) } }
        queue.asyncAfter(deadline: .now() + delay, execute: item); return item
    }
    private func escalateTerminate(_ p: Process, matches: @escaping () -> Bool) {
        guard p.isRunning else { return }; p.terminate()
        after(1, for: p) { _, proc in if matches() && proc.isRunning { kill(proc.processIdentifier, SIGKILL) } }
    }
    private func startSimctl(_ arguments: [String], captureStdout: Bool = true, onData: ((Process, Data) -> Void)? = nil,
                             onExit: @escaping (Process, Data) -> Void) throws -> Process {
        let p = Process(), pipe = Pipe(), reader = pipe.fileHandleForReading; var output = Data()
        func append(_ chunk: some Collection<UInt8>) {
            output.append(contentsOf: chunk)
            if output.count > 65536 { output.removeFirst(output.count - 65536) }
        }
        p.executableURL = executable; p.arguments = ["simctl"] + arguments
        p.environment = ProcessInfo.processInfo.environment.filter { !["OPENAI_API_KEY", "MAC_CU_DECISION_MODEL"].contains($0.key) }
        p.standardInput = FileHandle.nullDevice; p.standardOutput = captureStdout ? pipe : FileHandle.nullDevice; p.standardError = pipe
        reader.readabilityHandler = { [weak self, weak p] h in
            let d = h.availableData; guard !d.isEmpty else { h.readabilityHandler = nil; return }
            self?.queue.async { append(d); if let p { onData?(p, output) } }
        }
        p.terminationHandler = { [self] proc in
            self.queue.async {
                reader.readabilityHandler = nil
                let fd = reader.fileDescriptor, flags = fcntl(fd, F_GETFL)
                if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
                var buf = [UInt8](repeating: 0, count: 4096)
                while case let n = read(fd, &buf, buf.count), n > 0 { append(buf.prefix(n)) }
                onExit(proc, output)
            }
        }
        do { try p.run() } catch { reader.readabilityHandler = nil; throw error }
        return p
    }
    private func finiteCommand(_ arguments: [String], completion: @escaping (Result<String, Error>) -> Void) {
        var timedOut = false, deadline: DispatchWorkItem?
        func cmdErr(_ m: String) -> Error { NSError(domain: "SimulatorHostActions", code: 1, userInfo: [NSLocalizedDescriptionKey: m]) }
        do {
            let p = try startSimctl(arguments) { proc, out in
                guard self.finite === proc else { return }
                deadline?.cancel(); self.finite = nil; guard !self.closed else { return }
                let text = String(decoding: out, as: UTF8.self)
                if timedOut { completion(.failure(cmdErr("명령 시간이 초과되었습니다."))) }
                else if proc.terminationStatus == 0 { completion(.success(text)) }
                else { completion(.failure(cmdErr("명령 실패 (\(proc.terminationStatus)): \(text.suffix(2000))"))) }
            }
            finite = p
            deadline = after(timeout, for: p) { s, proc in
                guard s.finite === proc, proc.isRunning else { return }
                timedOut = true; s.escalateTerminate(proc) { s.finite === proc }
            }
        } catch { completion(.failure(error)) }
    }

    func startRecording(display: String? = nil) {
        guard hasValidDevice else { return state("정확한 기기 UDID가 필요합니다.", true) }
        guard let display, isValidDisplay(display) else { return state("녹화할 화면을 확인할 수 없습니다.", true) }
        guard !recordingAdmission else { return state("녹화가 준비 중이거나 진행 중입니다.", true) }
        recordingAdmission = true; let panel = NSSavePanel(); savePanel = panel
        panel.nameFieldStringValue = "Simulator Recording.mov"; panel.allowedContentTypes = [.quickTimeMovie]
        panel.begin { [weak self] resp in
            self?.savePanel = nil
            guard resp == .OK, let url = panel.url else { self?.recordingAdmission = false; self?.state("녹화 저장 취소"); return }
            self?.startRecording(to: url, display: display)
        }
    }
    func startRecording(to url: URL, display: String) {
        guard hasValidDevice, url.isFileURL, isValidDisplay(display) else { return state("녹화 대상이 올바르지 않습니다.", true) }
        queue.async { [self] in
            guard !closed else { return }
            guard recording == nil else { return state("녹화가 이미 진행 중이거나 종료 중입니다.", true) }
            do {
                let args = ["io", deviceID, "recordVideo", "--display=\(display)", url.path]
                let p = try startSimctl(args, captureStdout: false, onData: { p, out in
                    guard let rec = self.recording, rec.process === p, !rec.started, !rec.stopping, p.isRunning,
                          String(decoding: out, as: UTF8.self).contains("Recording started") else { return }
                    rec.started = true; self.recordState(true, "녹화 중")
                }) { p, out in
                    guard let rec = self.recording, rec.process === p else { return }; self.recording = nil
                    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                    let ok = rec.started && rec.stopping && !rec.timedOut && p.terminationStatus == 0 && size > 0
                    self.recordState(false, ok ? "녹화 저장됨: \(url.lastPathComponent)" : "녹화가 완료되지 않았습니다. 파일을 확인하세요.")
                    if !ok {
                        self.state("녹화 종료 오류 (\(p.terminationStatus)): \(String(decoding: out.suffix(2000), as: UTF8.self))", true)
                    }
                }
                recording = Recording(p); state("녹화를 시작하는 중…")
                after(15, for: p) { s, p in
                    guard let rec = s.recording, rec.process === p, !rec.started, !rec.stopping else { return }
                    s.state("녹화 시작 시간이 초과되었습니다.", true); s.stopOwnedRecording(rec)
                }
            } catch { state("녹화를 시작하지 못했습니다: \(error.localizedDescription)", true); recordState(false, "녹화 시작 실패") }
        }
    }
    func stopRecording() { queue.async { [self] in if let rec = recording { stopOwnedRecording(rec) } } }
    private func stopOwnedRecording(_ rec: Recording) {
        guard recording === rec, !rec.stopping else { return }
        rec.stopping = true; state("녹화를 마무리하는 중…")
        if rec.process.isRunning { kill(rec.process.processIdentifier, SIGINT) }
        after(10, for: rec.process) { s, p in
            guard let cur = s.recording, cur.process === p, p.isRunning else { return }
            s.state("녹화 마무리 시간이 초과되었습니다. 파일을 확인하세요.", true); cur.timedOut = true
            s.escalateTerminate(p) { s.recording?.process === p }
        }
    }
    func close() {
        acceptingUI = false; savePanel?.cancel(nil); savePanel = nil
        queue.async { [self] in
            guard !closed else { return }; closed = true
            if let p = finite { escalateTerminate(p) { self.finite === p } }
            if let rec = recording { stopOwnedRecording(rec) }
        }
    }
}

func simulatorRecordingDisplayID(activeID: String?, displays: [[String: Any]]?) -> String? {
    if let activeID, !activeID.isEmpty { return activeID }
    let integrated = (displays ?? []).filter { ($0["type"] as? [String: Any])?["integrated"] != nil }
    return integrated.count == 1 ? integrated.first?["displayId"].map(String.init(describing:)) : nil
}
