import Foundation
import Darwin

/// Targeted read only. No process launch, global enumeration, privilege change or fallback.
struct SimulatorTargetIdentity {
    let pid: Int32, start: [UInt64], path, deviceID: String
    static let pathLimit = 4096, argumentLimit = 1_048_576

    enum Failure: Error, Equatable, CustomStringConvertible {
        case invalidRequest, identityUnknown, identityChanged, targetUnavailable
        var description: String {
            switch self {
            case .invalidRequest: "Target identity requires a valid PID/device and a background thread."
            case .identityUnknown: "Cannot read complete target process identity."
            case .identityChanged: "Target lifetime or executable changed while reading identity."
            case .targetUnavailable: "Target device/state does not match, or the target is traced."
            }
        }
    }

    /// Four narrow reads permit deterministic boundary tests without real process access.
    struct Reads {
        var status: (Int32) throws -> proc_bsdinfo, path: (Int32) throws -> String
        var arguments: (Int32) throws -> [UInt8], canonicalPath: (String) throws -> String
        static let system = Reads(
            status: { pid in
                var info = proc_bsdinfo()
                let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
                return try checkedStatus(info, byteCount: n, pid: pid)
            },
            path: { pid in
                var buf = [UInt8](repeating: 0, count: pathLimit)
                let len = Int(proc_pidpath(pid, &buf, UInt32(buf.count)))
                return try pathString(buf, length: len)
            },
            arguments: { pid in
                var mib = [CTL_KERN, KERN_PROCARGS2, pid], buf = [UInt8](repeating: 0, count: argumentLimit), n = buf.count
                guard sysctl(&mib, 3, &buf, &n, nil, 0) == 0 else { throw Failure.identityUnknown }
                return try argumentBytes(buf, size: n)
            },
            canonicalPath: SimulatorTargetIdentity.canonicalPath
        )
    }

    static func read(pid: Int32, deviceID: String, reads: Reads = .system) throws -> Self {
        guard !Thread.isMainThread, pid > 0, let wanted = UUID(uuidString: deviceID)?.uuidString else { throw Failure.invalidRequest }
        let sz = Int32(MemoryLayout<proc_bsdinfo>.size)
        let before = try checkedStatus(reads.status(pid), byteCount: sz, pid: pid)
        let path = try reads.canonicalPath(reads.path(pid))
        let observed = try self.deviceID(in: reads.arguments(pid))
        let finalPath = try reads.canonicalPath(reads.path(pid))
        let after = try checkedStatus(reads.status(pid), byteCount: sz, pid: pid)
        guard before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec, path == finalPath else { throw Failure.identityChanged }
        guard observed == wanted, after.pbi_status == 2 || after.pbi_status == 3,
              after.pbi_flags & UInt32(PROC_FLAG_TRACED) == 0 else { throw Failure.targetUnavailable }
        return Self(pid: pid, start: [after.pbi_start_tvsec, after.pbi_start_tvusec], path: path, deviceID: wanted)
    }
    static func checkedStatus(_ info: proc_bsdinfo, byteCount: Int32, pid: Int32) throws -> proc_bsdinfo {
        guard pid > 0, byteCount == MemoryLayout<proc_bsdinfo>.size, info.pbi_pid == UInt32(pid),
              info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000 else { throw Failure.identityUnknown }
        return info
    }
    static func pathString(_ bytes: [UInt8], length: Int) throws -> String {
        guard length > 0, length < pathLimit, length < bytes.count, bytes[length] == 0, !bytes.prefix(length).contains(0),
              let s = String(bytes: bytes.prefix(length), encoding: .utf8), s.hasPrefix("/") else { throw Failure.identityUnknown }
        return s
    }
    static func canonicalPath(_ path: String) throws -> String {
        guard path.hasPrefix("/"), path.utf8.count < pathLimit, !path.utf8.contains(0) else { throw Failure.identityUnknown }
        var out = [CChar](repeating: 0, count: pathLimit)
        guard path.withCString({ Darwin.realpath($0, &out) }) != nil, let end = out.firstIndex(of: 0), end > 0,
              let s = String(bytes: out.prefix(end).map(UInt8.init(bitPattern:)), encoding: .utf8), s.hasPrefix("/") else {
            throw Failure.identityUnknown
        }
        return s
    }
    static func argumentBytes(_ bytes: [UInt8], size: Int) throws -> [UInt8] {
        guard size >= 5, size <= argumentLimit, size <= bytes.count else { throw Failure.identityUnknown }
        return Array(bytes.prefix(size))
    }
    /// Parse only SIMULATOR_UDID= after argc argument strings (little-endian hosts).
    static func deviceID(in bytes: [UInt8]) throws -> String {
        guard bytes.count >= 5, bytes.count <= argumentLimit else { throw Failure.identityUnknown }
        let argc = UInt32(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard argc > 0, argc < 65536, let execEnd = bytes[4...].firstIndex(of: 0), execEnd > 4 else { throw Failure.identityUnknown }
        var i = execEnd + 1, fields: [ArraySlice<UInt8>] = []
        while i < bytes.count, bytes[i] == 0 { i += 1 }
        while i < bytes.count {
            guard let end = bytes[i...].firstIndex(of: 0) else { throw Failure.identityUnknown }
            fields.append(bytes[i..<end]); i = end + 1
        }
        let key = Array("SIMULATOR_UDID=".utf8)
        let hits = fields.count >= Int(argc) ? fields.dropFirst(Int(argc)).filter { $0.starts(with: key) } : []
        guard hits.count == 1, hits[0].count == key.count + 36,
              let raw = String(bytes: hits[0].dropFirst(key.count), encoding: .ascii),
              let norm = UUID(uuidString: raw)?.uuidString, raw.uppercased() == norm else { throw Failure.identityUnknown }
        return norm
    }
}
