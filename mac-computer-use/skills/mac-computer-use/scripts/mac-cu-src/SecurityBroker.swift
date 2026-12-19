import CryptoKit
import Darwin
import Foundation
import Security

private let protectedBundleIDs: Set<String> = [
    "com.apple.securityagent", "com.apple.coreautha", "com.apple.usernotificationcenter",
    "com.apple.loginwindow", "com.apple.systempreferences", "com.apple.keychainaccess",
    "com.apple.passwords", "dev.oozoofrog.remotesudomac", "com.oozoofrog.oozoofrog",
    "com.apple.localauthentication.uiagent", "com.apple.tcc.authorizationpromptservice",
    "com.apple.coreservices.uiagent", "com.apple.accessibility.universalaccessauthwarn",
    "com.apple.security.keychain-circle-notification", "com.apple.authenticationservices.helper",
    "com.apple.authenticationservicescore.authenticationservicesagent",
    "com.apple.passwordmanagerbrowserextensionhelper", "com.apple.escrowsecurityalert",
    "com.apple.notificationcenterui",
]
private let protectedAppNames: Set<String> = [
    "securityagent", "coreautha", "usernotificationcenter", "loginwindow", "system settings",
    "system preferences", "시스템 설정", "keychain access", "키체인 접근", "passwords", "암호",
    "remotesudo", "oozoofrog", "우주개구리",
]
private let protectedTargets = protectedBundleIDs.union(protectedAppNames)
private let protectedBundlePrefixes = [
    "com.apple.tcc.", "com.apple.localauthentication.", "com.apple.authenticationservices", "com.apple.security.",
]

private func targetKey(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}

/// True for OS security, system settings and approval surfaces by name or bundle ID. `checkProtectedTarget`
/// hard-blocks these for get_app_state/act; `tutor` only labels them (read-only, highlight-only).
func isProtectedTarget(name: String, bundleID: String?) -> Bool {
    [name, bundleID].compactMap({ $0 }).map(targetKey).contains(where: { key in
        protectedTargets.contains(key) || protectedBundlePrefixes.contains(where: key.hasPrefix)
    })
}

func checkProtectedTarget(name: String, bundleID: String?) throws {
    if isProtectedTarget(name: name, bundleID: bundleID) {
        throw ToolError("OS security, system settings, and approval surfaces are strictly local-only and cannot be automated by mac-cu.", reason: .protectedSurface)
    }
}

// MARK: - Embedded credential sheets

/// Secure text input by role or subrole (AXSecureTextField, or a subrole naming Secure).
func isSecureTextRole(role: String?, subrole: String?) -> Bool {
    role?.caseInsensitiveCompare("AXSecureTextField") == .orderedSame
        || subrole?.range(of: "Secure", options: .caseInsensitive) != nil
}

/// Read-only accessors for one accessibility node; tests supply fakes, production reads AX.
struct CredentialProbe<Node> {
    let role: (Node) -> String?, subrole: (Node) -> String?, identifier: (Node) -> String?
    let children: (Node) -> [Node], parent: (Node) -> Node?
}

let credentialSheetRefusal = "mac-cu cannot operate an embedded credential or authentication sheet. Ask the user to complete it."
private let credentialHostMarkers = ["authentication", "credential", "passkey", "password", "keychain", "securityagent", "signin", "sign-in"]

/// A sheet or dialog window: the only hosts the credential detector inspects (ordinary windows keep the secure-field guard).
func isCredentialHost(role: String?, subrole: String?) -> Bool {
    role == "AXSheet" || (role == "AXWindow" && ["AXDialog", "AXSystemDialog", "AXSystemFloatingWindow"].contains(subrole ?? ""))
}

/// A sheet/dialog whose identifier names authentication, or that holds a secure text field within `limit` nodes.
/// Ordinary Save/Open/Alert sheets carry neither, so they stay operable.
func isCredentialSheet<N>(_ host: N, _ p: CredentialProbe<N>, limit: Int = 300) -> Bool {
    guard isCredentialHost(role: p.role(host), subrole: p.subrole(host)) else { return false }
    if let id = p.identifier(host)?.lowercased(), credentialHostMarkers.contains(where: id.contains) { return true }
    var queue = p.children(host), seen = 0
    while seen < queue.count, seen < limit {
        let node = queue[seen]; seen += 1
        if isSecureTextRole(role: p.role(node), subrole: p.subrole(node)) { return true }
        queue += p.children(node)
    }
    return false
}

/// The nearest enclosing credential sheet of `node` (the node itself included), within `depth` ancestors.
/// Non-credential sheets on the way are passed, so an ordinary sheet nested in a credential dialog stays blocked.
func credentialSheet<N>(containing node: N?, _ p: CredentialProbe<N>, depth: Int = 60) -> N? {
    var cur = node
    for _ in 0..<depth {
        guard let c = cur else { return nil }
        if isCredentialSheet(c, p) { return c }
        cur = p.parent(c)
    }
    return nil
}

struct RemoteAppLease: Equatable, Sendable {
    let leaseID: UUID
    let parametersDigest: String
}

enum AppApprovalDecision: Equatable {
    case accept, always, decline, remoteApproved(RemoteAppLease), remoteDenied, remoteProtectedTarget
}

final class ApprovalCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var onCancel: (() -> Void)?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func setHandler(_ handler: @escaping () -> Void) {
        let alreadyCancelled = lock.withLock {
            if cancelled { return true }
            onCancel = handler
            return false
        }
        if alreadyCancelled { handler() }
    }

    func cancel() {
        let handler = lock.withLock {
            cancelled = true
            let handler = onCancel
            onCancel = nil
            return handler
        }
        handler?()
    }
}

private final class ApprovalRace: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Int
    private var winner: AppApprovalDecision?
    let ready = DispatchSemaphore(value: 0)

    init(channels: Int) { pending = channels }

    func complete(_ decision: AppApprovalDecision?, cancelOther: ApprovalCancellation) {
        let finished = lock.withLock {
            guard winner == nil else { return false }
            pending -= 1
            winner = decision
            return winner != nil || pending == 0
        }
        guard finished else { return }
        if decision != nil { cancelOther.cancel() }
        ready.signal()
    }

    var decision: AppApprovalDecision? { lock.withLock { winner } }
}

private func checkApprovalCancellation(_ isCancelled: () -> Bool) throws {
    if isCancelled() { throw ToolError("The mac-cu app approval request was cancelled or the session disconnected.", reason: .cancelled) }
}

func raceAppApproval(
    local: @escaping (ApprovalCancellation) -> AppApprovalDecision?,
    remote: ((ApprovalCancellation) -> AppApprovalDecision?)?,
    isCancelled: () -> Bool
) throws -> AppApprovalDecision? {
    try checkApprovalCancellation(isCancelled)
    let race = ApprovalRace(channels: remote == nil ? 1 : 2)
    let localCancellation = ApprovalCancellation(), remoteCancellation = ApprovalCancellation()
    defer { localCancellation.cancel(); remoteCancellation.cancel() }
    DispatchQueue.global(qos: .userInitiated).async {
        race.complete(local(localCancellation), cancelOther: remoteCancellation)
    }
    if let remote {
        DispatchQueue.global(qos: .userInitiated).async {
            race.complete(remote(remoteCancellation), cancelOther: localCancellation)
        }
    }
    while race.ready.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
        try checkApprovalCancellation(isCancelled)
    }
    try checkApprovalCancellation(isCancelled)
    return race.decision
}

protocol AppApprovalSession: AnyObject {
    var approvedApps: Set<String> { get set }
    var remoteLeases: [String: RemoteAppLease] { get set }
    var requestCancelled: Bool { get }
}

protocol AppApprovalBroker {
    func authorizeAction(subject: String, sessionLabel: String, isCancelled: () -> Bool) throws -> AppApprovalDecision
    func consumeAction(lease: RemoteAppLease, subject: String, isCancelled: () -> Bool) throws
}

func approveApp(
    _ name: String, bundleID: String?, session: (any AppApprovalSession)?, sessionLabel: String,
    broker: () -> (client: (any AppApprovalBroker)?, localOnlyReason: String?),
    allowed: () -> Set<String>, save: () -> Void, focusBusy: () -> Bool,
    askLocal: @escaping (ApprovalCancellation) -> AppApprovalDecision?
) throws {
    try checkProtectedTarget(name: name, bundleID: bundleID)
    let appName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
    let subject = id.flatMap { $0.isEmpty ? nil : $0 } ?? appName
    let key = targetKey(subject), keys = Set([targetKey(appName), key])
    let isCancelled = { session?.requestCancelled == true }
    try checkApprovalCancellation(isCancelled)

    if session?.approvedApps.isDisjoint(with: keys) == false || !allowed().isDisjoint(with: keys) {
        try checkApprovalCancellation(isCancelled)
        return
    }

    func consume(_ lease: RemoteAppLease, using client: (any AppApprovalBroker)?) throws {
        do {
            guard let client else { throw ToolError("The approval broker is unavailable.") }
            try client.consumeAction(lease: lease, subject: subject, isCancelled: isCancelled)
        } catch {
            session?.remoteLeases.removeValue(forKey: key)
            try checkApprovalCancellation(isCancelled)
            let reason = (error as? ToolError).map { " \($0.message)" } ?? ""
            throw ToolError("Remote approval for “\(appName)” could not be verified. The lease was cleared.\(reason) Request approval again before using this app.")
        }
        try checkApprovalCancellation(isCancelled)
    }

    if let lease = session?.remoteLeases[key] {
        try consume(lease, using: broker().client)
        return
    }
    if focusBusy() {
        throw ToolError("Desktop focus is held. End the foreground interaction before opening another app approval.")
    }

    let (client, localOnlyReason) = broker()
    let remote = client.map { client in
        { (cancellation: ApprovalCancellation) in
            try? client.authorizeAction(subject: subject, sessionLabel: sessionLabel, isCancelled: { cancellation.isCancelled })
        }
    }
    let decision = try raceAppApproval(local: askLocal, remote: remote, isCancelled: isCancelled)
    try checkApprovalCancellation(isCancelled)
    switch decision {
    case .accept: session?.approvedApps.formUnion(keys)
    case .always: session?.approvedApps.formUnion(keys); save()
    case .decline:
        throw ToolError("The user did not allow mac-cu to use “\(appName)”. Do not try another way to use it.", reason: .approvalDenied)
    case .remoteDenied:
        throw ToolError("The user declined remote approval to use “\(appName)”. Do not try another way to use it.", reason: .approvalDenied)
    case .remoteProtectedTarget:
        throw ToolError("The approval broker refused “\(appName)” as a protected system or approval app. This target is strictly local-only.", reason: .protectedSurface)
    case .remoteApproved(let lease):
        try consume(lease, using: client)
        session?.remoteLeases[key] = lease
    case nil:
        let detail = localOnlyReason.map { " \($0)" } ?? ""
        throw ToolError("Approval to use “\(appName)” did not complete within 3 minutes.\(detail)", reason: .approvalTimeout)
    }
}

struct RemoteSudoBrokerClient: AppApprovalBroker {
    private static let kind = "mac_ui_app"
    private static let operation = "observe_and_act"
    private static let maxFrameBytes = 2 * 1024 * 1024
    private static let adHocSignature: UInt32 = 0x0002 // kSecCodeSignatureAdhoc
    private static let appleSigningRequirement: SecRequirement? = {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement)
        return status == errSecSuccess ? requirement : nil
    }()

    private let socketURL: URL
    private let teamIdentifier: String
    private let signingIdentifier: String

    // RemoteSudo kept the daemon socket directory name from its predecessor; the path is its live contract.
    init(
        socketURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/kc-secret/ipc.sock"),
        teamIdentifier: String = "HY47J4787Q", signingIdentifier: String = "dev.oozoofrog.RemoteSudoMac"
    ) {
        self.socketURL = socketURL
        self.teamIdentifier = teamIdentifier
        self.signingIdentifier = signingIdentifier
    }

    static func isSelfAppleSigned() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        return appleSigningInfo(code) != nil
    }

    private static func appleSigningInfo(_ code: SecCode) -> [String: Any]? {
        var information: CFDictionary?
        var staticCode: SecStaticCode?
        guard let requirement = appleSigningRequirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let flags = info[kSecCodeInfoFlags as String] as? UInt32,
              flags & adHocSignature == 0 else { return nil }
        return info
    }

    private struct Request<Payload: Encodable>: Encodable {
        let id: UUID
        let method: String
        let authorizeAction: Payload?
        let consumeAction: Payload?
    }

    private struct Authorization: Encodable {
        let kind = RemoteSudoBrokerClient.kind
        let subject: String
        let operation = RemoteSudoBrokerClient.operation
        let summary: String
        let parametersDigest: String
        let onBehalfOf: String
        let requestedTTLSeconds = 900
        let requestedMaxUses = 50
        let risk = "standard"
        let allowRemoteUnlock = true
        let preferRemoteUnlock = false
    }

    private struct Consumption: Encodable {
        let leaseId: UUID
        let kind = RemoteSudoBrokerClient.kind
        let subject: String
        let operation = RemoteSudoBrokerClient.operation
        let parametersDigest: String
    }

    private struct Response: Decodable {
        struct Authorized: Decodable {
            let leaseId: UUID
            let kind: String
            let subject: String
            let operation: String
            let parametersDigest: String
            let expiresAt: Date
            let remainingUses: Int
            let authMethod: String
        }
        struct Consumed: Decodable {
            let leaseId: UUID
            let expiresAt: Date
        }
        struct Failure: Decodable {
            let error: String
            let message: String

            var refusal: ToolError {
                ToolError("The approval broker refused the request (\(error)): \(message)")
            }
        }
        let id: UUID
        let ok: Bool
        let exitCode: Int
        let error: Failure?
        let actionAuthorized: Authorized?
        let actionConsumed: Consumed?
    }

    private static func decodeReply(_ data: Data, requestID: UUID) throws -> Response {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let reply = try? decoder.decode(Response.self, from: data) else {
            throw ToolError("The RemoteSudo approval reply is malformed.")
        }
        guard reply.id == requestID else { throw ToolError("The RemoteSudo approval reply has an unexpected request ID.") }
        guard (reply.ok && reply.exitCode == 0 && reply.error == nil)
            || (!reply.ok && reply.exitCode != 0 && reply.error != nil) else {
            throw ToolError("The RemoteSudo approval reply has an invalid status.")
        }
        return reply
    }

    static func authorizationResult(
        _ data: Data, requestID: UUID, subject: String, parametersDigest: String
    ) throws -> AppApprovalDecision {
        let reply = try decodeReply(data, requestID: requestID)
        if let failure = reply.error {
            if failure.error == "approval_denied" { return .remoteDenied }
            // RemoteSudo uses lease_denied for protected targets and other lease refusals.
            if failure.error == "lease_denied",
               failure.message == "'\(subject)' is a protected system or approval app and cannot be automated." {
                return .remoteProtectedTarget
            }
            throw failure.refusal
        }
        guard let lease = reply.actionAuthorized, lease.remainingUses > 0, lease.expiresAt > Date(),
              !lease.authMethod.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              lease.kind == kind, lease.subject.lowercased() == subject.lowercased(),
              lease.operation == operation, lease.parametersDigest == parametersDigest else {
            throw ToolError("The approval broker did not return an active app lease matching the request.")
        }
        return .remoteApproved(RemoteAppLease(leaseID: lease.leaseId, parametersDigest: parametersDigest))
    }

    static func checkConsumption(_ data: Data, requestID: UUID, leaseID: UUID) throws {
        let reply = try decodeReply(data, requestID: requestID)
        if let failure = reply.error { throw failure.refusal }
        guard let consumed = reply.actionConsumed, consumed.leaseId == leaseID, consumed.expiresAt > Date() else {
            throw ToolError("The approval broker did not confirm consumption of the active app lease.")
        }
    }

    func authorizeAction(subject: String, sessionLabel: String, isCancelled: () -> Bool) throws -> AppApprovalDecision {
        try checkProtectedTarget(name: subject, bundleID: nil)
        let binding = [Self.kind, subject, Self.operation].joined(separator: "\n")
        let digest = SHA256.hash(data: Data(binding.utf8)).map { String(format: "%02x", $0) }.joined()
        let payload = Authorization(subject: subject, summary: "Allow mac-cu to observe and act in \(subject).",
                                    parametersDigest: digest, onBehalfOf: sessionLabel)
        let id = UUID()
        let request = Request(id: id, method: "authorize_action", authorizeAction: payload, consumeAction: nil)
        let reply = try exchange(Self.frame(JSONEncoder().encode(request)), timeout: 180, isCancelled: isCancelled)
        return try Self.authorizationResult(reply, requestID: id, subject: subject, parametersDigest: digest)
    }

    static func consumptionFrame(requestID: UUID, lease: RemoteAppLease, subject: String) throws -> Data {
        let payload = Consumption(leaseId: lease.leaseID, subject: subject, parametersDigest: lease.parametersDigest)
        let request = Request(id: requestID, method: "consume_action", authorizeAction: nil, consumeAction: payload)
        return try frame(JSONEncoder().encode(request))
    }

    func consumeAction(lease: RemoteAppLease, subject: String, isCancelled: () -> Bool) throws {
        try checkProtectedTarget(name: subject, bundleID: nil)
        let id = UUID()
        let reply = try exchange(Self.consumptionFrame(requestID: id, lease: lease, subject: subject),
                                 timeout: 5, isCancelled: isCancelled)
        try Self.checkConsumption(reply, requestID: id, leaseID: lease.leaseID)
    }

    static func frame(_ data: Data) throws -> Data {
        guard (1...maxFrameBytes).contains(data.count) else { throw ToolError("The RemoteSudo approval request has an invalid length.") }
        var length = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(data)
        return frame
    }

    static func framePayloadSize(_ length: UInt32) throws -> Int {
        let count = Int(UInt32(bigEndian: length))
        guard (1...maxFrameBytes).contains(count) else { throw ToolError("The RemoteSudo approval reply has an invalid length.") }
        return count
    }

    func checkSocketPath() throws {
        for (url, fileType) in [(socketURL.deletingLastPathComponent(), S_IFDIR), (socketURL, S_IFSOCK)] {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == fileType else {
                throw ToolError("The RemoteSudo approval socket or its parent has an unexpected type or owner.")
            }
        }
    }

    private func checkPeer(_ fd: Int32) throws {
        var uid: uid_t = 0, gid: gid_t = 0
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        let localSocketLevel: Int32 = 0, localPeerToken: Int32 = 0x006 // SOL_LOCAL, LOCAL_PEERTOKEN
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, localSocketLevel, localPeerToken, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token) else {
            throw ToolError("Could not verify the RemoteSudo approval socket peer.")
        }
        let audit = withUnsafeBytes(of: &token) { Data($0) }
        var peer: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: audit] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer,
              let info = Self.appleSigningInfo(peer),
              info[kSecCodeInfoTeamIdentifier as String] as? String == teamIdentifier,
              info[kSecCodeInfoIdentifier as String] as? String == signingIdentifier else {
            throw ToolError("The RemoteSudo approval socket peer does not match the required signing identity.")
        }
    }

    private func exchange(_ frame: Data, timeout: Double, isCancelled: () -> Bool) throws -> Data {
        try checkApprovalCancellation(isCancelled)
        try checkSocketPath()
        var address = sockaddr_un()
        let path = socketURL.path.utf8CString
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw ToolError("The RemoteSudo approval socket path is too long.")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map(UInt8.init(bitPattern:))) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ToolError("Could not open the RemoteSudo approval socket.") }
        defer { close(fd) }
        var noSignal: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw ToolError("Could not configure the RemoteSudo approval socket.")
        }

        let deadline = DispatchTime.now() + timeout
        try checkApprovalCancellation(isCancelled)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if connected != 0 {
            guard errno == EINPROGRESS || errno == EINTR else { throw ToolError("The RemoteSudo approval broker is unavailable.") }
            try wait(fd, for: POLLOUT, until: deadline, isCancelled: isCancelled)
            var socketError: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &size) == 0, socketError == 0 else {
                throw ToolError("The RemoteSudo approval broker is unavailable.")
            }
        }
        try checkPeer(fd)

        var payload = frame
        try payload.withUnsafeMutableBytes { buffer in
            try transfer(fd, buffer: buffer, writing: true, until: deadline, isCancelled: isCancelled)
        }
        var length: UInt32 = 0
        try withUnsafeMutableBytes(of: &length) { buffer in
            try transfer(fd, buffer: buffer, writing: false, until: deadline, isCancelled: isCancelled)
        }
        var reply = Data(count: try Self.framePayloadSize(length))
        try reply.withUnsafeMutableBytes { buffer in
            try transfer(fd, buffer: buffer, writing: false, until: deadline, isCancelled: isCancelled)
        }
        try checkApprovalCancellation(isCancelled)
        return reply
    }

    private func transfer(
        _ fd: Int32, buffer: UnsafeMutableRawBufferPointer, writing: Bool,
        until deadline: DispatchTime, isCancelled: () -> Bool
    ) throws {
        guard let base = buffer.baseAddress else { return }
        var offset = 0
        while offset < buffer.count {
            try wait(fd, for: writing ? POLLOUT : POLLIN, until: deadline, isCancelled: isCancelled)
            try checkApprovalCancellation(isCancelled)
            let length = buffer.count - offset
            let size = writing ? send(fd, base + offset, length, 0) : recv(fd, base + offset, length, 0)
            if size < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            guard size > 0 else { throw ToolError("The RemoteSudo approval connection closed before the reply completed.") }
            offset += size
        }
    }

    private func wait(_ fd: Int32, for events: Int32, until deadline: DispatchTime, isCancelled: () -> Bool) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            try checkApprovalCancellation(isCancelled)
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { throw ToolError("The RemoteSudo approval broker timed out.") }
            let milliseconds = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
            let result = poll(&descriptor, 1, Int32(min(milliseconds, 50)))
            if result > 0 {
                if descriptor.revents & descriptor.events != 0 { return }
                throw ToolError("The RemoteSudo approval connection closed.")
            }
            if result < 0, errno != EINTR { throw ToolError("The RemoteSudo approval connection failed.") }
        }
    }
}
