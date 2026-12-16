// Companion Protocol v1 publisher: a one-way Unix socket from the mac-cu daemon to an authenticated desktop companion.
// Runs on its own serial queue with non-blocking sockets; callers (handleQueue, DesktopFocus, TutorRuntime, approval)
// only enqueue state changes and never wait on a subscriber. No AppKit: tests/companion-selfcheck.swift links this file.
//
// Peer verification mirrors RemoteSudoBrokerClient's peer check (getpeereid, LOCAL_PEERTOKEN, SecCode) without sharing
// or changing it; the approval broker keeps its own code path.
import CoreGraphics
import Darwin
import Foundation
import Security

// MARK: - Peer authentication

/// What the kernel and code signing report about a connected peer.
struct CompanionPeerIdentity: Equatable {
    var uid: uid_t
    var teamIdentifier: String?
    var signingIdentifier: String?
    /// `kSecCodeSignatureAdhoc` is set on the signature.
    var adHoc: Bool
    /// The dynamic code is valid against `anchor apple generic` (an Apple-issued certificate chain).
    var appleAnchored: Bool
}

/// The only accepted companion: same user, team HY47J4787Q, identifier com.froloth.pacepup, valid non-ad-hoc Apple chain.
struct CompanionPeerPolicy {
    var expectedUID: uid_t = geteuid()
    var teamIdentifier = "HY47J4787Q"
    var signingIdentifier = "com.froloth.pacepup"

    func allows(_ peer: CompanionPeerIdentity?) -> Bool {
        guard let peer else { return false }
        return peer.uid == expectedUID && peer.appleAnchored && !peer.adHoc
            && peer.teamIdentifier == teamIdentifier && peer.signingIdentifier == signingIdentifier
    }
}

/// Reads a connected socket's peer identity. Tests inject closures; production uses `CompanionCodeSigningPeerReader`.
protocol CompanionPeerReading {
    func identity(of fd: Int32) -> CompanionPeerIdentity?
}

struct CompanionClosurePeerReader: CompanionPeerReading {
    let read: (Int32) -> CompanionPeerIdentity?
    func identity(of fd: Int32) -> CompanionPeerIdentity? { read(fd) }
}

struct CompanionCodeSigningPeerReader: CompanionPeerReading {
    private static let adHocSignature: UInt32 = 0x0002 // kSecCodeSignatureAdhoc
    private static let appleRequirement: SecRequirement? = {
        var requirement: SecRequirement?
        return SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess ? requirement : nil
    }()

    func identity(of fd: Int32) -> CompanionPeerIdentity? {
        var uid: uid_t = 0, gid: gid_t = 0
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        let localSocketLevel: Int32 = 0, localPeerToken: Int32 = 0x006 // SOL_LOCAL, LOCAL_PEERTOKEN
        guard getpeereid(fd, &uid, &gid) == 0,
              getsockopt(fd, localSocketLevel, localPeerToken, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token) else { return nil }
        let audit = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: audit] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return nil }
        let anchored = Self.appleRequirement.map { SecCodeCheckValidity(code, [], $0) == errSecSuccess } ?? false
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any] else {
            return CompanionPeerIdentity(uid: uid, teamIdentifier: nil, signingIdentifier: nil, adHoc: true, appleAnchored: false)
        }
        let flags = info[kSecCodeInfoFlags as String] as? UInt32 ?? Self.adHocSignature
        return CompanionPeerIdentity(uid: uid, teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String,
                                     signingIdentifier: info[kSecCodeInfoIdentifier as String] as? String,
                                     adHoc: flags & Self.adHocSignature != 0, appleAnchored: anchored)
    }
}

// MARK: - Publisher

final class CompanionPublisher {
    struct Configuration {
        var socketURL: URL
        var reader: any CompanionPeerReading = CompanionCodeSigningPeerReader()
        var policy = CompanionPeerPolicy()
        var maxSubscribers = 4
        /// A subscriber that has not drained a started frame for this long is dropped.
        var stallTimeoutMs: UInt64 = 2000
        var geometryIntervalMs: UInt64 = 100
        var heartbeatIntervalMs: UInt64 = 1000
    }

    static var defaultSocketURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/mac-cu/companion-v1.sock")
    }

    private final class Subscriber {
        let fd: Int32
        var readSource: DispatchSourceRead?
        var inFlight = Data(), offset = 0
        /// Only the newest unsent frame is kept: older ones are superseded (bounded latest-frame coalescing).
        var pending: Data?
        var blockedSinceMs: UInt64?
        init(fd: Int32) { self.fd = fd }
    }

    let queue = DispatchQueue(label: "mac-cu.companion")
    let epoch = UUID().uuidString
    private let config: Configuration
    private var reducer = CompanionActivityReducer()
    private var seq: UInt64 = 0
    private var lastState: CompanionActivityState?
    private var lastPublishMs: UInt64 = 0
    private var geometryFlushPending = false, retryPending = false
    private var deadlineGeneration = 0
    private var heartbeat: DispatchSourceTimer?
    private var subscribers: [ObjectIdentifier: Subscriber] = [:]
    private var listenSource: DispatchSourceRead?
    private var boundSocket: (dev: dev_t, ino: ino_t)?
    private var stopped = false

    init(_ config: Configuration) { self.config = config }

    // MARK: Lifecycle

    /// Binds the socket (parent 0700 and socket 0600, both owned by this user, neither a symlink) and starts accepting.
    func start() throws {
        try queue.sync {
            let path = config.socketURL.path, parent = config.socketURL.deletingLastPathComponent().path
            try Self.prepareParent(parent)
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else {
                    throw CompanionProtocolError.invalidValue("an unexpected file occupies the companion socket path")
                }
                unlink(path)
            }
            var address = sockaddr_un()
            let bytes = path.utf8CString
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw CompanionProtocolError.invalidValue("socket path too long") }
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw CompanionProtocolError.invalidValue("socket") }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0, chmod(path, 0o600) == 0, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK,
                  info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600,
                  Self.configure(fd), listen(fd, 8) == 0 else {
                close(fd); if bound == 0 { unlink(path) }
                throw CompanionProtocolError.invalidValue("could not bind the companion socket")
            }
            boundSocket = (info.st_dev, info.st_ino)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptPending(fd) }
            source.setCancelHandler { close(fd) }
            listenSource = source
            source.resume()
        }
    }

    /// Closes every connection and removes the socket this publisher bound. Idempotent; call off the publisher queue.
    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            listenSource?.cancel(); listenSource = nil
            for s in subscribers.values { drop(s) }
            heartbeat?.cancel(); heartbeat = nil
            var info = stat()
            let path = config.socketURL.path
            if let b = boundSocket, lstat(path, &info) == 0, info.st_dev == b.dev, info.st_ino == b.ino { unlink(path) }
            boundSocket = nil
        }
    }

    private static func prepareParent(_ path: String) throws {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard mkdir(path, 0o700) == 0 || errno == EEXIST, lstat(path, &info) == 0 else {
                throw CompanionProtocolError.invalidValue("cannot create the companion socket directory")
            }
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw CompanionProtocolError.invalidValue("the companion socket directory has an unexpected type or owner")
        }
        if info.st_mode & 0o777 != 0o700 {
            let dir = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard dir >= 0 else { throw CompanionProtocolError.invalidValue("cannot open the companion socket directory") }
            defer { close(dir) }
            guard fchmod(dir, 0o700) == 0 else { throw CompanionProtocolError.invalidValue("cannot restrict the companion socket directory") }
        }
    }

    /// Non-blocking, close-on-exec and no SIGPIPE.
    static func configure(_ fd: Int32) -> Bool {
        var one: Int32 = 1
        let flags = fcntl(fd, F_GETFL)
        return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
            && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    // MARK: Subscribers

    private func acceptPending(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; return }
            admit(fd)
        }
    }

    /// Takes ownership of a connected descriptor: verifies the peer, then pushes the current snapshot at once.
    func attach(_ fd: Int32) { queue.async { self.admit(fd) } }

    private func admit(_ fd: Int32) {
        guard !stopped, subscribers.count < config.maxSubscribers, Self.configure(fd),
              config.policy.allows(config.reader.identity(of: fd)) else { close(fd); return }
        let s = Subscriber(fd: fd)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        // One-way protocol: end of stream, an error or any byte from the subscriber closes the connection.
        source.setEventHandler { [weak self, weak s] in
            guard let self, let s else { return }
            var scratch = [UInt8](repeating: 0, count: 64)
            let n = recv(fd, &scratch, scratch.count, 0)
            if n < 0, errno == EAGAIN || errno == EINTR { return }
            self.drop(s)
        }
        source.setCancelHandler { close(fd) }
        s.readSource = source
        subscribers[ObjectIdentifier(s)] = s
        source.resume()
        let state = currentState(nowMs: companionMonotonicMs())
        if let frame = makeFrame(state) { enqueue(frame, to: s) }
    }

    private func drop(_ s: Subscriber) {
        guard subscribers.removeValue(forKey: ObjectIdentifier(s)) != nil else { return }
        s.readSource?.cancel(); s.readSource = nil
        s.inFlight = Data(); s.pending = nil
    }

    private func enqueue(_ frame: Data, to s: Subscriber) {
        if s.offset < s.inFlight.count { s.pending = frame } else { s.inFlight = frame; s.offset = 0 }
        flush(s)
    }

    private func flush(_ s: Subscriber) {
        let now = companionMonotonicMs()
        while true {
            if s.offset >= s.inFlight.count {
                guard let next = s.pending else { s.blockedSinceMs = nil; return }
                s.inFlight = next; s.offset = 0; s.pending = nil
            }
            let sent = s.inFlight.withUnsafeBytes { buffer in
                send(s.fd, buffer.baseAddress! + s.offset, buffer.count - s.offset, 0)
            }
            if sent > 0 { s.offset += sent; s.blockedSinceMs = nil; continue }
            if sent < 0, errno == EINTR { continue }
            if sent < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                let since = s.blockedSinceMs ?? now
                s.blockedSinceMs = since
                if now - since >= config.stallTimeoutMs { drop(s) } else { scheduleRetry() }
                return
            }
            drop(s); return // EPIPE, ECONNRESET and the like
        }
    }

    private func scheduleRetry() {
        guard !retryPending else { return }
        retryPending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
            guard let self else { return }
            self.retryPending = false
            for s in self.subscribers.values where s.blockedSinceMs != nil { self.flush(s) }
        }
    }

    // MARK: State changes (publisher queue)

    func mutate(_ change: @escaping (inout CompanionActivityReducer, UInt64) -> Void) {
        queue.async {
            guard !self.stopped else { return }
            let now = companionMonotonicMs()
            change(&self.reducer, now)
            self.evaluate(nowMs: now)
        }
    }

    private func currentState(nowMs: UInt64) -> CompanionActivityState {
        reducer.prune(nowMs: nowMs)
        return reducer.state(nowMs: nowMs)
    }

    /// Mode, risk, queue, outcome and tutor changes publish at once; geometry-only changes at most every 100 ms.
    private func evaluate(nowMs now: UInt64) {
        let state = currentState(nowMs: now)
        defer { scheduleDeadline(nowMs: now); updateHeartbeat(state) }
        guard let last = lastState, state != last else { if lastState == nil { publish(state, nowMs: now) }; return }
        guard state.differsOnlyInGeometry(from: last) else { return publish(state, nowMs: now) }
        let due = lastPublishMs + config.geometryIntervalMs
        if now >= due { return publish(state, nowMs: now) }
        guard !geometryFlushPending else { return }
        geometryFlushPending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(due - now))) { [weak self] in
            guard let self, !self.stopped else { return }
            self.geometryFlushPending = false
            self.evaluate(nowMs: companionMonotonicMs())
        }
    }

    private func scheduleDeadline(nowMs: UInt64) {
        deadlineGeneration += 1
        guard let at = reducer.nextDeadline(nowMs: nowMs) else { return }
        let generation = deadlineGeneration
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(at - nowMs))) { [weak self] in
            guard let self, !self.stopped, self.deadlineGeneration == generation else { return }
            self.evaluate(nowMs: companionMonotonicMs())
        }
    }

    /// While the state is non-idle (ttlMs > 0) the latest state is re-sent every second.
    private func updateHeartbeat(_ state: CompanionActivityState) {
        if state.ttlMs == 0 { heartbeat?.cancel(); heartbeat = nil; return }
        guard heartbeat == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.milliseconds(Int(config.heartbeatIntervalMs))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let now = companionMonotonicMs()
            let state = self.currentState(nowMs: now)
            if state.ttlMs == 0 { self.evaluate(nowMs: now); return }
            if now - self.lastPublishMs + 50 >= self.config.heartbeatIntervalMs { self.publish(state, nowMs: now) }
        }
        heartbeat = timer
        timer.resume()
    }

    private func makeFrame(_ state: CompanionActivityState) -> Data? {
        seq += 1
        let snapshot = CompanionSnapshot(state: state, epoch: epoch, seq: seq, issuedMs: companionMonotonicMs())
        return (try? snapshot.encoded()).flatMap { try? CompanionFraming.frame($0) }
    }

    private func publish(_ state: CompanionActivityState, nowMs: UInt64) {
        lastState = state; lastPublishMs = nowMs
        guard !subscribers.isEmpty, let frame = makeFrame(state) else { return }
        for s in subscribers.values { enqueue(frame, to: s) }
    }

    // MARK: Inspection (tests and diagnostics)

    var subscriberCount: Int { queue.sync { subscribers.count } }
    var publishedState: CompanionActivityState? { queue.sync { lastState } }
    /// Waits until earlier enqueued changes have run.
    func drain() { queue.sync {} }
}

// MARK: - Bridge

/// Process-wide entry for mac-cu hooks. Every call is a cheap, non-blocking no-op until `start()` succeeds (unit tests,
/// MCP probes and CLI helpers never start it). Tokens are allocated synchronously; state changes run on the publisher queue.
final class CompanionBridge {
    static let shared = CompanionBridge()

    private let lock = NSLock()
    private var publisher: CompanionPublisher?
    private var nextToken: UInt64 = 0
    private var tutorToken = CompanionScopeToken.inert

    var isRunning: Bool { lock.withLock { publisher != nil } }

    /// Starts the daemon's publisher. Failure is logged and leaves the bridge inert; mac-cu keeps working without it.
    func start(_ config: CompanionPublisher.Configuration = .init(socketURL: CompanionPublisher.defaultSocketURL)) {
        lock.lock(); defer { lock.unlock() }
        guard publisher == nil else { return }
        let p = CompanionPublisher(config)
        do { try p.start(); publisher = p } catch { fputs("mac-cu: companion publisher disabled: \(error)\n", stderr) }
    }

    func stop() {
        let p = lock.withLock { () -> CompanionPublisher? in defer { publisher = nil; tutorToken = .inert }; return publisher }
        p?.stop()
    }

    private func allocate() -> (CompanionPublisher, CompanionScopeToken)? {
        lock.withLock {
            guard let publisher else { return nil }
            nextToken += 1
            return (publisher, CompanionScopeToken(rawValue: nextToken))
        }
    }
    private var active: CompanionPublisher? { lock.withLock { publisher } }

    /// Primary display height in points, the flip axis between AppKit and the top-left `cg-global-pt-v1` space.
    static func primaryHeight() -> Double { Double(CGDisplayBounds(CGMainDisplayID()).height) }

    static func rects(_ frames: [CGRect]) -> [CompanionRect] { frames.compactMap(CompanionRect.init(covering:)) }

    /// Enters a scoped activity. Pass top-left global frames (AX coordinates) to avoid; none for sealed modes.
    func begin(_ mode: CompanionMode, risk: CompanionRisk = .none, avoid frames: [CGRect] = []) -> CompanionScopeToken {
        guard let (p, token) = allocate() else { return .inert }
        let avoid = mode.isSealed ? [] : Self.rects(frames)
        let height = avoid.isEmpty ? 0 : Self.primaryHeight()
        p.mutate { r, _ in r.enter(token, CompanionScope(mode: mode, risk: risk, avoid: avoid, primaryHeight: height)) }
        return token
    }

    func update(_ token: CompanionScopeToken, risk: CompanionRisk) {
        guard token != .inert, let p = active else { return }
        p.mutate { r, _ in r.update(token) { $0.risk = risk } }
    }

    func end(_ token: CompanionScopeToken, outcome: CompanionOutcome = .none) {
        guard token != .inert, let p = active else { return }
        p.mutate { r, now in r.exit(token, outcome: outcome, nowMs: now) }
    }

    /// A refusal on a protected target, secure field or credential sheet: `protected` for 1.5 s, with no geometry.
    func pulseProtected() {
        guard let (p, token) = allocate() else { return }
        p.mutate { r, now in
            r.enter(token, CompanionScope(mode: .protected, expiresMs: now + CompanionWire.protectedPulseMs))
        }
    }

    func setQueued(_ queued: Bool) {
        guard let p = active else { return }
        p.mutate { r, _ in r.queued = queued }
    }

    /// The single Tutor walkthrough. A protected surface is published as `protected` with no geometry or counts.
    func setTutor(_ summary: CompanionTutorSummary, protectedSurface: Bool, avoid frames: [CGRect]) {
        let created: (CompanionPublisher, CompanionScopeToken)? = lock.withLock {
            guard let publisher else { return nil }
            if tutorToken == .inert { nextToken += 1; tutorToken = CompanionScopeToken(rawValue: nextToken) }
            return (publisher, tutorToken)
        }
        guard let (p, token) = created else { return }
        let sealed = protectedSurface || summary.tone == .protected
        let avoid = sealed ? [] : Self.rects(frames)
        let scope = CompanionScope(mode: .tutor, avoid: avoid, primaryHeight: avoid.isEmpty ? 0 : Self.primaryHeight(),
                                   tutor: sealed ? nil : summary, protectedSurface: sealed)
        p.mutate { r, _ in r.enter(token, scope) }
    }

    func clearTutor() {
        let ended: (CompanionPublisher, CompanionScopeToken)? = lock.withLock {
            guard let publisher, tutorToken != .inert else { return nil }
            defer { tutorToken = .inert }
            return (publisher, tutorToken)
        }
        guard let (p, token) = ended else { return }
        p.mutate { r, now in r.exit(token, nowMs: now) }
    }
}
