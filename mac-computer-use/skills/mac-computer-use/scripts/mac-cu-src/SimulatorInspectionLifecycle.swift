import Foundation
import ObjectiveC
import Darwin

/// A Simulator boot is the kernel lifetime of its own launchd_sim, not a SimDevice pointer.
struct SimulatorBootIdentity: Equatable {
    let deviceID: String, pid: Int32, seconds, microseconds: UInt64, executable: String
    var key: String { "\(deviceID):\(pid):\(seconds):\(microseconds):\(executable)" }
    static func deviceID(in bytes: [UInt8]) -> String? { try? SimulatorTargetIdentity.deviceID(in: bytes) }
    static func read(pid: Int32) -> Self? {
        let sys = SimulatorTargetIdentity.Reads.system
        func info() -> proc_bsdinfo? { (try? sys.status(pid)).flatMap { $0.pbi_uid == getuid() && $0.pbi_status != 5 ? $0 : nil } }
        guard pid > 0, let before = info(), let exe = try? sys.path(pid), (exe as NSString).lastPathComponent == "launchd_sim",
              let args = try? sys.arguments(pid), let device = deviceID(in: args), let after = info(),
              before.pbi_start_tvsec == after.pbi_start_tvsec, before.pbi_start_tvusec == after.pbi_start_tvusec else { return nil }
        return Self(deviceID: device, pid: pid, seconds: after.pbi_start_tvsec, microseconds: after.pbi_start_tvusec, executable: exe)
    }
    static func current(deviceID: String) -> Self? {
        guard let wanted = UUID(uuidString: deviceID)?.uuidString else { return nil }
        let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard needed > 0, needed <= 1_048_576 else { return nil }
        var pids = [Int32](repeating: 0, count: Int(needed) / MemoryLayout<Int32>.size + 128)
        let cap = Int32(pids.count * MemoryLayout<Int32>.size)
        let count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, cap)
        guard count > 0, count < cap else { return nil }
        let matches = pids.prefix(Int(count) / MemoryLayout<Int32>.size).compactMap { pid -> Self? in
            var name = [CChar](repeating: 0, count: 64)
            guard pid > 0, proc_name(pid, &name, 64) > 0, String(cString: name) == "launchd_sim",
                  let id = read(pid: pid), id.deviceID == wanted else { return nil }
            return id
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// Host generations persist across window close/reopen. No lock enters main or handleQueue.
enum SimulatorInspectionHost {
    private struct Record: Equatable { let boot: SimulatorBootIdentity; let presentation, runtime: String }
    private static let lock = NSLock()
    private static var records: [String: Record] = [:], generation: UInt64 = 0

    static func invalidate(deviceID: String) {
        lock.withLock { records.removeValue(forKey: deviceID); SimulatorAXHostLifecycle.shared.invalidate(deviceID: deviceID) }
    }
    static func presentation(device: NSObject, screen: ActiveScreen?) -> String {
        let size = screen?.points ?? screenSize(of: device)
        return "\(screen?.id ?? "main")|\(screen?.rotation ?? "rot0")|\(screen?.guestRotation ?? "rot0")|\(size.width)x\(size.height)"
    }
    static func runtimeFingerprint(identifier: Any?, build: Any?) -> String? {
        func tok(_ raw: Any?, _ max: Int) -> String? {
            guard let s = raw as? String, !s.isEmpty, s.utf8.count < max, !s.contains("|"),
                  s.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return s
        }
        guard let id = tok(identifier, 256), let b = tok(build, 64) else { return nil }
        return "\(id)|\(b)"
    }
    /// Read only the build under the selected runtime object's authoritative root.
    static func runtimeBuild(root: URL) -> (build: String, source: URL)? {
        guard root.isFileURL, root.path.hasPrefix("/") else { return nil }
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let src = base.appendingPathComponent("System/Library/CoreServices/SystemVersion.plist").resolvingSymlinksInPath().standardizedFileURL
        guard src.path.hasPrefix(base.path + "/"), let meta = try? src.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              meta.isRegularFile == true, let sz = meta.fileSize, (1...65536).contains(sz),
              let fh = try? FileHandle(forReadingFrom: src) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 65537), (1...65536).contains(data.count),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let build = plist["ProductBuildVersion"] as? String, build.utf8.count < 64,
              build.range(of: #"\A[0-9]+[A-Z][0-9]+[a-z]?\z"#, options: .regularExpression) != nil else { return nil }
        return (build, src)
    }
    static func runtimeMetadata(_ runtime: NSObject) -> (fingerprint: String, source: URL)? {
        let fw = URL(fileURLWithPath: "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator").resolvingSymlinksInPath().path
        guard let img = class_getImageName(type(of: runtime)), URL(fileURLWithPath: String(cString: img)).resolvingSymlinksInPath().path == fw,
              runtime.responds(to: NSSelectorFromString("identifier")), runtime.responds(to: NSSelectorFromString("root")),
              let root = runtime.value(forKey: "root") as? String, root.hasPrefix("/"), root.utf8.count < 4096,
              !root.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let meta = runtimeBuild(root: URL(fileURLWithPath: root)),
              let fp = runtimeFingerprint(identifier: runtime.value(forKey: "identifier"), build: meta.build) else { return nil }
        return (fp, meta.source)
    }
    static func prepare(device: NSObject, screen: ActiveScreen?) throws -> SimulatorAXScope {
        guard !Thread.isMainThread else { throw ToolError("Inspection identity requires background dispatch.") }
        let id = udid(of: device)
        guard isBooted(device), let boot = SimulatorBootIdentity.current(deviceID: id),
              let rtObj = device.value(forKey: "runtime") as? NSObject, let meta = runtimeMetadata(rtObj) else {
            invalidate(deviceID: id); throw ToolError("시뮬레이터의 현재 부팅 수명과 런타임을 확인할 수 없습니다.")
        }
        let pres = presentation(device: device, screen: screen), runtime = meta.fingerprint
        let record = Record(boot: boot, presentation: pres, runtime: runtime)
        return try lock.withLock {
            if records[id] != record || (try? SimulatorAXHostLifecycle.shared.current(deviceID: id)) == nil {
                generation &+= 1; records[id] = record
                SimulatorAXHostLifecycle.shared.update(deviceID: id, bootIdentity: boot.key, presentation: pres, generation: generation, runtime: runtime)
            }
            return try SimulatorAXHostLifecycle.shared.current(deviceID: id)
        }
    }
}
