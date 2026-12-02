import Foundation
import Darwin

struct SimulatorPreparationError: LocalizedError {
    enum Kind { case other, failed, timedOut, cancelled }
    let message: String; var kind: Kind, status: Int32, standardError: String
    var errorDescription: String? { message }
    init(_ message: String, kind: Kind = .other, status: Int32 = 0, standardError: String = "") {
        (self.message, self.kind, self.status, self.standardError) = (message, kind, status, standardError)
    }
    func agentText(command: String, prefix: String = "") -> String {
        switch kind {
        case .cancelled: return "\(command) was cancelled."
        case .timedOut: return "\(command) timed out."
        case .other: return "\(command) failed: \(message)"
        case .failed:
            let lines = standardError.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
                let t = raw.trimmingCharacters(in: .whitespaces)
                let clean = !prefix.isEmpty && t.hasPrefix(prefix) ? String(t.dropFirst(prefix.count)) : t
                return clean.isEmpty ? nil : clean
            }
            return lines.isEmpty ? "\(command) failed (exit status \(status))." : lines.joined(separator: "\n")
        }
    }
}
struct PreparedSimulatorType { let id, name, family: String; let minimum, maximum: UInt64 }
struct PreparedSimulatorRuntime {
    let id, name, platform, build: String, available: Bool, version: UInt64, supportedTypes: Set<String>?
    var title: String { "\(name) · \(build) · \(id)" }
}
struct PreparedSimulatorDevice {
    let id, name, runtimeID, runtime, typeID, state: String, available: Bool
    var booted: Bool { state == "Booted" }
    var stateTitle: String { ["Booted": "실행 중", "Booting": "부팅 중", "Shutdown": "종료됨", "Shutting Down": "종료 중"][state] ?? state }
    var canStart: Bool { available && ["Booted", "Booting", "Shutdown"].contains(state) }
    func matches(query: String, filter: SimulatorPreparationFilter) -> Bool {
        guard (filter != .available || available) && (filter != .booted || booted) else { return false }
        let text = "\(name) \(id) \(runtime) \(state) \(stateTitle)"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }
}
enum SimulatorPreparationFilter: Int, CaseIterable {
    case all, available, booted
    var title: String { ["전체 기기", "사용 가능한 기기", "실행 중인 기기"][rawValue] }
}

struct SimulatorPreparationInventory {
    static let supportedPlatforms = ["iOS", "watchOS", "tvOS", "visionOS"]
    static let empty = Self(developerDirectory: "", devices: [], runtimes: [], types: [])
    let developerDirectory: String, devices: [PreparedSimulatorDevice], runtimes: [PreparedSimulatorRuntime], types: [PreparedSimulatorType]
    static func version(_ value: String) -> UInt64 {
        let p = value.split(separator: ".").prefix(3).map { UInt64($0) ?? 0 }
        return (p.first ?? 0) << 16 | (p.count > 1 ? p[1] : 0) << 8 | (p.count > 2 ? p[2] : 0)
    }
    static func decode(_ text: String, developerDirectory: String) throws -> Self {
        guard let data = text.data(using: .utf8), let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawRuntimes = root["runtimes"] as? [[String: Any]], let rawTypes = root["devicetypes"] as? [[String: Any]],
              let rawDevices = root["devices"] as? [String: [[String: Any]]] else {
            throw SimulatorPreparationError("Xcode의 시뮬레이터 목록을 읽을 수 없습니다.")
        }
        let runtimes = rawRuntimes.compactMap { item -> PreparedSimulatorRuntime? in
            guard let id = item["identifier"] as? String, let name = item["name"] as? String else { return nil }
            let supported = (item["supportedDeviceTypes"] as? [[String: Any]]).map { Set($0.compactMap { $0["identifier"] as? String }) }
            let platform = item["platform"] as? String ?? supportedPlatforms.first { id.contains(".\($0)-") } ?? ""
            return PreparedSimulatorRuntime(id: id, name: name, platform: platform, build: item["buildversion"] as? String ?? "",
                available: item["isAvailable"] as? Bool ?? false, version: version(item["version"] as? String ?? "0"), supportedTypes: supported)
        }.sorted { $0.version == $1.version ? $0.id < $1.id : $0.version > $1.version }
        let runtimeByID = Dictionary(runtimes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let types = rawTypes.compactMap { item -> PreparedSimulatorType? in
            guard let id = item["identifier"] as? String, let name = item["name"] as? String else { return nil }
            return PreparedSimulatorType(id: id, name: name, family: item["productFamily"] as? String ?? "",
                minimum: (item["minRuntimeVersion"] as? NSNumber)?.uint64Value ?? 0,
                maximum: (item["maxRuntimeVersion"] as? NSNumber)?.uint64Value ?? UInt64(UInt32.max))
        }
        let devices = rawDevices.flatMap { runtimeID, rows -> [PreparedSimulatorDevice] in
            let rt = runtimeByID[runtimeID]
            return rows.compactMap { item in
                guard let id = item["udid"] as? String, let name = item["name"] as? String else { return nil }
                return PreparedSimulatorDevice(id: id, name: name, runtimeID: runtimeID, runtime: rt?.title ?? runtimeID,
                    typeID: item["deviceTypeIdentifier"] as? String ?? "", state: item["state"] as? String ?? "Unknown",
                    available: (item["isAvailable"] as? Bool ?? false) && (rt?.available == true))
            }
        }.sorted { $0.booted == $1.booted ? ($0.name == $1.name ? $0.id < $1.id : $0.name < $1.name) : $0.booted }
        return Self(developerDirectory: developerDirectory, devices: devices, runtimes: runtimes, types: types)
    }
    func compatibleTypes(for runtimeID: String) -> [PreparedSimulatorType] {
        guard let rt = runtimes.first(where: { $0.id == runtimeID && $0.available }) else { return [] }
        let families = ["iOS": ["iPhone", "iPad"], "watchOS": ["Apple Watch"], "tvOS": ["Apple TV"], "visionOS": ["Apple Vision"]]
        return types.filter { type in
            if let supported = rt.supportedTypes { return supported.contains(type.id) }
            let parts = (runtimeID.components(separatedBy: ".SimRuntime.").last ?? "").split(separator: "-").dropFirst()
            guard !parts.isEmpty, parts.allSatisfy({ UInt($0) != nil }) else { return false }
            return families[rt.platform]?.contains(type.family) == true && type.minimum <= rt.version && rt.version <= type.maximum
        }
    }
}

final class SimulatorPreparationTask {
    private let lock = NSLock(); private var cancelled = false, developerDirectory: String?
    var onOutput: (String) -> Void = { _ in }
    func selectDeveloperDirectory(_ path: String) { lock.withLock { developerDirectory = path } }
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func checkCancellation() throws {
        if isCancelled { throw SimulatorPreparationError("작업이 취소되었습니다. 이미 생성·설치·실행된 항목은 유지합니다. 목록을 새로고침하세요.", kind: .cancelled) }
    }
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 60, stream: Bool = true) throws -> String {
        try checkCancellation()
        let out = Pipe(), err = Pipe()
        let outR = out.fileHandleForReading.fileDescriptor, outW = out.fileHandleForWriting.fileDescriptor
        let errR = err.fileHandleForReading.fileDescriptor, errW = err.fileHandleForWriting.fileDescriptor
        var actions: posix_spawn_file_actions_t?; posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        for (r, w, dst) in [(outR, outW, STDOUT_FILENO), (errR, errW, STDERR_FILENO)] {
            posix_spawn_file_actions_adddup2(&actions, w, dst); posix_spawn_file_actions_addclose(&actions, r); posix_spawn_file_actions_addclose(&actions, w)
        }
        var attr: posix_spawnattr_t?; posix_spawnattr_init(&attr); defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)); posix_spawnattr_setpgroup(&attr, 0)
        var env = ProcessInfo.processInfo.environment.filter { ["HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE"].contains($0.key) }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        if let path = lock.withLock({ developerDirectory }) { env["DEVELOPER_DIR"] = path }
        let argv = ([executable] + arguments).map { strdup($0) } + [nil], envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let code = argv.withUnsafeBufferPointer { a in envp.withUnsafeBufferPointer { e in
            posix_spawn(&pid, executable, &actions, &attr, a.baseAddress!, e.baseAddress!)
        } }
        out.fileHandleForWriting.closeFile(); err.fileHandleForWriting.closeFile()
        defer { out.fileHandleForReading.closeFile(); err.fileHandleForReading.closeFile() }
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        for fd in [outR, errR] { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
        let started = ProcessInfo.processInfo.systemUptime, stdoutLimit = stream ? 65_536 : 8_388_608
        var stopping: TimeInterval?, timedOut = false, status: Int32 = 0, exceeded = false
        var stdout = Data(), stderr = Data(), pending = Data(), lastOutput = started, buffer = [UInt8](repeating: 0, count: 16_384)
        func drain(_ fd: Int32, isOut: Bool, into data: inout Data, limit: Int) {
            for _ in 0..<16 {
                let n = read(fd, &buffer, buffer.count); if n <= 0 { break }
                let chunk = Data(buffer.prefix(n))
                if stream { pending.append(chunk); if pending.count > 16_384 { pending.removeFirst(pending.count - 16_384) } }
                data.append(chunk)
                if data.count > limit { if isOut { exceeded = true }; data.removeFirst(data.count - limit) }
            }
        }
        func drainAll() { drain(outR, isOut: true, into: &stdout, limit: stdoutLimit); drain(errR, isOut: false, into: &stderr, limit: 65_536) }
        while true {
            drainAll()
            let now = ProcessInfo.processInfo.systemUptime
            if stream && !pending.isEmpty && now - lastOutput >= 0.1 {
                onOutput(String(decoding: pending, as: UTF8.self)); pending.removeAll(keepingCapacity: true); lastOutput = now
            }
            if stopping == nil && (isCancelled || now - started >= timeout) { timedOut = !isCancelled; stopping = now; kill(-pid, SIGTERM) }
            if let stopping, now - stopping >= 0.5 { kill(-pid, SIGKILL) }
            if stopping == nil || now - stopping! >= 0.5 {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid { break }
                if waited == -1 && errno != EINTR { throw POSIXError(.ECHILD) }
            }
            usleep(20_000)
        }
        drainAll()
        if stream && !pending.isEmpty { onOutput(String(decoding: pending, as: UTF8.self)) }
        try checkCancellation()
        if timedOut { throw SimulatorPreparationError("제한 시간을 초과했습니다. 이미 준비한 항목은 유지합니다. 목록을 새로고침하세요.", kind: .timedOut) }
        let text = String(decoding: stdout, as: UTF8.self)
        guard status == 0 else {
            let errText = String(String(decoding: stderr, as: UTF8.self).suffix(4000))
            throw SimulatorPreparationError("명령이 완료되지 않았습니다 (종료 상태 \(status)).\n\(errText)\n\(text.suffix(2000))",
                                            kind: .failed, status: status, standardError: errText)
        }
        if exceeded && !stream { throw SimulatorPreparationError("목록 응답이 너무 큽니다. Xcode에서 기기 상태를 확인하세요.") }
        return text
    }
}

final class SimulatorPreparationBackend {
    typealias Execute = (String, [String], TimeInterval, Bool) throws -> String
    private let execute: Execute, selectDeveloperDirectory: (String) -> Void, claims: () -> [String: String]
    private var developerDirectory: String?
    convenience init(task: SimulatorPreparationTask, claims: @escaping () -> [String: String]) {
        self.init(execute: task.run, selectDeveloperDirectory: task.selectDeveloperDirectory, claims: claims)
    }
    init(execute: @escaping Execute, selectDeveloperDirectory: @escaping (String) -> Void = { _ in }, claims: @escaping () -> [String: String] = { [:] }) {
        (self.execute, self.selectDeveloperDirectory, self.claims) = (execute, selectDeveloperDirectory, claims)
    }
    private func ensure(_ ok: Bool, _ msg: String) throws { if !ok { throw SimulatorPreparationError(msg) } }
    private func xcrun(_ args: [String], timeout: TimeInterval = 60, stream: Bool = true) throws -> String { try execute("/usr/bin/xcrun", args, timeout, stream) }
    func inventory() throws -> SimulatorPreparationInventory {
        let path = try developerDirectory ?? execute("/usr/bin/xcode-select", ["-p"], 10, false).trimmingCharacters(in: .whitespacesAndNewlines)
        try ensure(path.hasSuffix("/Contents/Developer"),
                   "전체 Xcode가 필요합니다. Xcode를 설치하고 활성 개발자 경로를 선택하세요. mac-cu는 개발자 경로를 임의 변경하지 않습니다.")
        selectDeveloperDirectory(path); developerDirectory = path
        return try .decode(xcrun(["simctl", "list", "--json"], timeout: 30, stream: false), developerDirectory: path)
    }
    func boot(_ id: String) throws -> SimulatorPreparationInventory {
        try ensure(UUID(uuidString: id) != nil, "정확한 기기 UDID를 선택하세요.")
        let before = try inventory()
        guard let dev = before.devices.first(where: { $0.id == id }), dev.canStart else {
            throw SimulatorPreparationError("기기가 없거나 런타임을 사용할 수 없습니다. 목록을 새로고침하세요.")
        }
        try ensure(claims()[id] == nil, "다른 세션의 사용 기록이 있습니다. 해당 세션에서 확인한 뒤 실행하세요.")
        if dev.state == "Shutdown" { _ = try xcrun(["simctl", "boot", id]) }
        _ = try xcrun(["simctl", "bootstatus", id], timeout: 180)
        let after = try inventory()
        try ensure(after.devices.first(where: { $0.id == id })?.booted == true, "실행 명령 후 실제 부팅 상태를 확인하지 못했습니다.")
        return after
    }
    func create(name: String, typeID: String, runtimeID: String) throws -> (String, SimulatorPreparationInventory) {
        let clean = try Self.deviceName(name), before = try inventory()
        try ensure(before.compatibleTypes(for: runtimeID).contains { $0.id == typeID }, "선택한 런타임에서 지원하는 기기 유형을 선택하세요.")
        let id = try xcrun(["simctl", "create", clean, typeID, runtimeID]).trimmingCharacters(in: .whitespacesAndNewlines)
        try ensure(UUID(uuidString: id) != nil, "생성한 기기의 UDID를 받지 못했습니다. 목록에서 실제 상태를 확인하세요.")
        let after = try inventory()
        try ensure(after.devices.contains { $0.id == id && $0.runtimeID == runtimeID && $0.typeID == typeID && $0.name == clean },
                   "생성 명령 후 실제 기기를 확인하지 못했습니다.")
        return (id, after)
    }
    static func deviceName(_ name: String) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 80, !clean.hasPrefix("-"),
              !clean.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw SimulatorPreparationError("기기 이름은 제어 문자 없이 1~80자로 입력하세요. 첫 글자에 -는 사용할 수 없습니다.")
        }
        return clean
    }
    func installRuntime(platform: String, image: URL? = nil) throws -> SimulatorPreparationInventory {
        try ensure(SimulatorPreparationInventory.supportedPlatforms.contains(platform), "지원하는 플랫폼을 선택하세요.")
        let before = try inventory()
        if let image {
            let ok = image.isFileURL && image.pathExtension.lowercased() == "dmg"
                && (try? image.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true && FileManager.default.isReadableFile(atPath: image.path)
            try ensure(ok, "기존 런타임 DMG 파일을 선택하세요.")
            _ = try execute("/usr/bin/xcodebuild", ["-importPlatform", image.path], 3600, true)
        } else { _ = try execute("/usr/bin/xcodebuild", ["-downloadPlatform", platform], 7200, true) }
        let after = try inventory()
        if image == nil {
            try ensure(after.runtimes.contains { $0.available && $0.platform == platform },
                       "설치 명령은 끝났지만 선택 플랫폼의 사용 가능한 런타임을 확인하지 못했습니다.")
        } else {
            let changed = after.runtimes.contains { rt in rt.available && !before.runtimes.contains { $0.id == rt.id && $0.build == rt.build && $0.available } }
            try ensure(changed, "가져오기 명령은 끝났지만 새로 사용 가능해진 런타임은 확인하지 못했습니다. 이미 설치된 이미지일 수 있습니다. 목록을 확인하세요.")
        }
        return after
    }
}

typealias SimulatorBackendFactory = (SimulatorPreparationTask) -> SimulatorPreparationBackend
typealias SimulatorOpenLCD = (String, SimulatorPreparationTask) throws -> String

struct SimulatorPreparationRunner {
    let backendFactory: SimulatorBackendFactory, claims: () -> [String: String], openLCD: SimulatorOpenLCD
    func bootAndOpenLCD(_ id: String, task: SimulatorPreparationTask, backend: SimulatorPreparationBackend? = nil) throws -> SimulatorPreparationInventory {
        let updated = try (backend ?? backendFactory(task)).boot(id)
        try task.checkCancellation()
        guard claims()[id] == nil else { throw SimulatorPreparationError("다른 세션이 사용 중입니다. LCD를 열지 않았습니다.") }
        _ = try openLCD(id, task); return updated
    }
    func runAsync<T>(on queue: DispatchQueue = .global(qos: .utility), task: SimulatorPreparationTask = SimulatorPreparationTask(),
                     work: @escaping (SimulatorPreparationBackend, SimulatorPreparationTask) throws -> T,
                     completion: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            let result = Result { let v = try work(backendFactory(task), task); try task.checkCancellation(); return v }
            DispatchQueue.main.async { completion(result) }
        }
    }
    static func compactError(_ text: String, limit: Int = 160) -> String {
        String((text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text).trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }
}
