import CryptoKit
import Darwin
import Foundation

enum XCTestSocketError: String, LocalizedError {
    case closed = "The XCTest socket closed.", timeout = "The XCTest socket deadline expired."
    case cancelled = "The XCTest request was cancelled.", frame = "Invalid XCTest socket frame."
    var errorDescription: String? { rawValue }
}

struct XCTestSocket {
    let fd: Int32, key: SymmetricKey
    enum Direction: UInt8 { case request = 1, reply = 2; var limit: Int { self == .request ? 16_384 : 1_048_576 } }
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func frame(_ data: Data, as dir: Direction, key: SymmetricKey) throws -> Data {
        guard data.count <= dir.limit - 28,
              let body = try AES.GCM.seal(data, using: key, authenticating: [dir.rawValue]).combined else { throw XCTestSocketError.frame }
        var len = UInt32(body.count).bigEndian
        return withUnsafeBytes(of: &len) { Data($0) } + body
    }
    static func open(_ frame: Data, as dir: Direction, key: SymmetricKey) throws -> Data? {
        guard frame.count >= 4 else { return nil }
        let size = Int(frame.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (28...dir.limit).contains(size), frame.count <= size + 4 else { throw XCTestSocketError.frame }
        guard frame.count == size + 4 else { return nil }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: frame.dropFirst(4)), using: key, authenticating: [dir.rawValue])
    }
    static func wait(_ fd: Int32, events: Int16, until deadline: Double, cancelled: () -> Bool = { false }) throws {
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        while now < deadline {
            if cancelled() { throw XCTestSocketError.cancelled }
            let rc = poll(&pfd, 1, Int32(min(250, ceil(max(0, deadline - now) * 1000))))
            if rc > 0 { guard pfd.revents & events != 0 else { throw XCTestSocketError.closed }; return }
            if rc < 0 && errno != EINTR { throw XCTestSocketError.closed }
        }
        throw XCTestSocketError.timeout
    }
    private func io(_ count: Int, events: Int16, until deadline: Double, cancelled: () -> Bool, _ step: (Int) -> Int) throws {
        var off = 0
        while off < count {
            try Self.wait(fd, events: events, until: deadline, cancelled: cancelled)
            let n = step(off)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw XCTestSocketError.closed }
            off += n
        }
    }
    private func read(_ count: Int, until deadline: Double, cancelled: () -> Bool) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buf in
            try io(count, events: Int16(POLLIN), until: deadline, cancelled: cancelled) { recv(fd, buf.baseAddress! + $0, count - $0, MSG_DONTWAIT) }
        }
        return data
    }
    func receive(_ dir: Direction, until deadline: Double, cancelled: () -> Bool = { false }) throws -> Data {
        let hdr = try read(4, until: deadline, cancelled: cancelled)
        let size = Int(hdr.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (28...dir.limit).contains(size),
              let data = try Self.open(hdr + read(size, until: deadline, cancelled: cancelled), as: dir, key: key) else { throw XCTestSocketError.frame }
        return data
    }
    func send(_ data: Data, as dir: Direction, until deadline: Double, cancelled: () -> Bool = { false }) throws {
        try Self.frame(data, as: dir, key: key).withUnsafeBytes { buf in
            try io(buf.count, events: Int16(POLLOUT), until: deadline, cancelled: cancelled) { Darwin.send(fd, buf.baseAddress! + $0, buf.count - $0, MSG_DONTWAIT) }
        }
    }
}
