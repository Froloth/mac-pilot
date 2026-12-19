import AppKit
import ApplicationServices
import Darwin
import Foundation

private final class TestSession: AppApprovalSession {
    var approvedApps: Set<String> = []
    var remoteLeases: [String: RemoteAppLease] = [:]
    var requestCancelled: Bool { false }
}

private final class MockBroker: AppApprovalBroker {
    let lease = RemoteAppLease(leaseID: UUID(), parametersDigest: String(repeating: "a", count: 64))
    let localStarted = DispatchSemaphore(value: 0)
    var consumed: [RemoteAppLease] = []
    var revoked = false

    func authorizeAction(subject: String, sessionLabel: String, isCancelled: () -> Bool) throws -> AppApprovalDecision {
        require(subject == "dev.example.Editor" && sessionLabel == "self-check", "broker authorization binding")
        require(localStarted.wait(timeout: .now() + 2) == .success, "local prompt started before mock reply")
        require(!isCancelled(), "winner still active")
        return .remoteApproved(lease)
    }

    func consumeAction(lease: RemoteAppLease, subject: String, isCancelled: () -> Bool) throws {
        require(subject == "dev.example.Editor" && lease == self.lease, "broker consumption binding")
        consumed.append(lease)
        if revoked { throw ToolError("mock revoked") }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

private final class FakeAX {
    let role: String, subrole: String?, id: String?, kids: [FakeAX]
    weak var parent: FakeAX?
    init(_ role: String, _ subrole: String? = nil, id: String? = nil, kids: [FakeAX] = []) {
        self.role = role; self.subrole = subrole; self.id = id; self.kids = kids
        kids.forEach { $0.parent = self }
    }
}

private func require(_ condition: Bool, _ label: String) {
    if !condition { fatalError(label) }
}

private func expectError(_ fragment: String, reason: RecoveryReason? = nil, _ run: () throws -> Void) {
    do {
        try run()
        fatalError("Expected refusal containing \(fragment)")
    } catch let error as ToolError {
        if let reason { require(error.reason == reason, "Wrong recovery reason for " + fragment) }
        require(error.message.contains(fragment), "Unexpected error: \(error.message)")
    } catch {
        fatalError("Unexpected error type: \(error)")
    }
}

@main struct SecurityBrokerChecks {
    static func main() throws {
        try checkRecovery()
        checkProtectedTargets()
        checkFocusedSecureFields()
        checkCredentialSheets()
        checkCredentialSheetInput()
        try checkAuthorizationReply()
        try checkBrokerFailures()
        try checkConsumptionWire()
        try checkFrameLimit()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("broker-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try checkRemoteLease(savedAllowList: scratch.appendingPathComponent("always-allow.txt"))
        try checkRace()
        checkLocalOnlyTimeout()
        try checkSocketPin(scratch)
        if CommandLine.arguments.contains("--expect-ad-hoc") {
            require(!RemoteSudoBrokerClient.isSelfAppleSigned(), "ad-hoc executable cannot use the remote broker")
            print("PASS ad-hoc executable disables remote approval")
        }
        print("PASS security broker self-check")
    }

    static func checkRecovery() throws {
        let read = SafeNextCall.getAppState(app: "Fixture", screenshot: false)
        for (seen, expected, actual, code) in [(false, "open", "closed", "foreground_readback_required"),
                                             (true, "open", "  ", "foreground_explanation_required"),
                                             (true, " open", "open ", "foreground_explanation_required")] {
            do {
                try checkForegroundEvidence(readBack: seen, expected: expected, observed: actual)
                fatalError("Admitted missing evidence")
            } catch let e as ToolError {
                let info = refusalResult(e, next: read).dict("structuredContent")!
                require(info.dict("recovery")?.str("reason") == code && info["next_call"] == nil, code)
            }
        }
        try checkForegroundEvidence(readBack: true, expected: "open", observed: "closed")
        let stale = refusalResult(ToolError("old", reason: .staleTarget), next: read)
        require(stale.dict("structuredContent")?.dict("next_call")?.str("tool") == "get_app_state", "missing safe read")
        var batch = textResult("diagnostic", isError: true)
        batch["structuredContent"] = ["effect": "partial", "completed": 1, "failedStep": 2, "skipped": 1,
                                      "capture_id": "private-fixture", "coordination": ["waiting": []]]
        for (reason, action) in [(RecoveryReason.authentication, "ask_user"), (.approvalDenied, "stop"),
                                 (.cancelled, "stop"), (.approvalTimeout, "stop"), (.staleTarget, "reconcile")] {
            let reply = withRecovery(batch, reason: reason)
            let info = reply.dict("structuredContent")!, recovery = info.dict("recovery")!
            require(info.str("effect") == "partial" && info.int("completed") == 1 && info.int("failedStep") == 2
                    && info.int("skipped") == 1 && info.dict("coordination") != nil && info.str("capture_id") == "private-fixture",
                    "lost batch metadata")
            require(reply.bool("isError") == true && info["next_call"] == nil && recovery.str("action") == action, action)
            require((recovery["guidance"] != nil) == (reason == .authentication), "unexpected handoff")
            let hint = info.str("hint")!
            require(!hint.isEmpty && hint.count <= 200 && reply.dicts("content")![0].str("text")!.contains(hint), "text fallback")
            require(!String(describing: recovery).contains("private-fixture") && !hint.contains("private-fixture"), "leaked context")
        }
        let access = withRecovery(textResult("permission", isError: true), reason: .accessibility)
        require(access.dict("structuredContent")?.dict("recovery")?["guidance"] as? [String] == ["manual", "defer"], "no Tutor without access")
        print("PASS foreground evidence, safe reads, partial recovery, stop decisions and permission guidance")
    }

    static func checkProtectedTargets() {
        let names = ["SecurityAgent", "CoreAuthA", "UserNotificationCenter", "loginwindow", "System Settings",
                     "System Preferences", "시스템 설정", "Keychain Access", "키체인 접근", "Passwords", "암호",
                     "RemoteSudo", "Oozoofrog", "우주개구리"]
        let bundleIDs = ["com.apple.securityagent", "com.apple.coreautha", "com.apple.usernotificationcenter",
                         "com.apple.loginwindow", "com.apple.systempreferences", "com.apple.keychainaccess",
                         "com.apple.passwords", "dev.oozoofrog.remotesudomac", "com.oozoofrog.oozoofrog",
                         "com.apple.localauthentication.uiagent", "com.apple.tcc.authorizationpromptservice",
                         "com.apple.coreservices.uiagent", "com.apple.accessibility.universalaccessauthwarn",
                         "com.apple.security.keychain-circle-notification", "com.apple.authenticationservices.helper",
                         "com.apple.authenticationservicescore.authenticationservicesagent",
                         "com.apple.passwordmanagerbrowserextensionhelper", "com.apple.escrowsecurityalert",
                         "com.apple.notificationcenterui"]
        let prefixed = ["com.apple.tcc.example", "com.apple.localauthentication.example",
                        "com.apple.authenticationservicesexample", "com.apple.security.example"]
        var targets: [(String, String?)] = names.map { (" \($0.uppercased())\n", "dev.example.App") }
        targets += (bundleIDs + prefixed).map { ("Alias", "\t\($0.uppercased()) ") }
        targets += (bundleIDs + prefixed).map { ($0, nil) }
        let session = TestSession()
        for (name, id) in targets {
            let key = (id ?? name).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            session.approvedApps = [key]
            session.remoteLeases[key] = RemoteAppLease(leaseID: UUID(), parametersDigest: "protected")
            expectError("strictly local-only", reason: .protectedSurface) {
                try approveApp(name, bundleID: id, session: session, sessionLabel: "self-check",
                               broker: { fatalError("accessed remote broker for protected target") },
                               allowed: { fatalError("read allowlist for protected target") },
                               save: { fatalError("wrote allowlist for protected target") },
                               focusBusy: { fatalError("reached focus guard for protected target") },
                               askLocal: { _ in fatalError("opened local dialog for protected target") })
            }
        }
        try! checkProtectedTarget(name: "Safari", bundleID: "COM.APPLE.SAFARI")
        print("PASS protected macOS names, bundle IDs and prefixes denied before allowlists and broker")
        print("PASS Safari remains eligible for approval")
    }

    static func checkFocusedSecureFields() {
        let session = Session(app: .current)
        let focused = AXUIElementCreateApplication(-2)
        let secureRoles = [("AXSecureTextField", ""), ("AXTextField", "AXSecureTextField")]
        let actions = [["type": "type_text", "text": "x"], ["type": "press_key", "key": "x"]]
        for action in actions {
            for (role, subrole) in secureRoles {
                for secureRoot in [1, 2] {
                    var focusReads = 0
                    expectError("focused secure text field", reason: .authentication) {
                        _ = try run(action, session: session) { node, attribute in
                            switch attribute {
                            case kAXFocusedUIElementAttribute:
                                focusReads += 1
                                let expected = secureRoot == 1 || focusReads == 1
                                    ? session.root : AXUIElementCreateApplication(session.app.processIdentifier)
                                require(CFEqual(node, expected), "queried target app focus")
                                return focusReads == secureRoot ? focused : nil
                            case kAXRoleAttribute: return role as CFString
                            case kAXSubroleAttribute: return subrole as CFString
                            default: fatalError("Unexpected AX attribute: \(attribute)")
                            }
                        }
                    }
                    require(focusReads == secureRoot, "checked focused element on the expected path")
                }
            }
        }
        expectError("Unknown key") {
            _ = try run(["type": "press_key", "key": "invalid-key"], session: session) { _, attribute in
                switch attribute {
                case kAXFocusedUIElementAttribute: return focused
                case kAXRoleAttribute: return "AXTextField" as CFString
                default: return nil
                }
            }
        }
        print("PASS type_text and press_key reject focused secure roles and subroles on both AX roots")
    }

    static func checkCredentialSheets() {
        let probe = CredentialProbe<FakeAX>(role: { $0.role }, subrole: { $0.subrole }, identifier: { $0.id },
                                            children: { $0.kids }, parent: { $0.parent })
        let ok = FakeAX("AXButton"), alert = FakeAX("AXSheet", kids: [FakeAX("AXStaticText"), ok, FakeAX("AXButton")])
        let saveName = FakeAX("AXTextField")
        let save = FakeAX("AXSheet", kids: [saveName, FakeAX("AXPopUpButton"), FakeAX("AXScrollArea", kids: [FakeAX("AXOutline", kids: [FakeAX("AXRow")])]), FakeAX("AXButton")])
        let pageSecure = FakeAX("AXSecureTextField")
        let window = FakeAX("AXWindow", "AXStandardWindow", kids: [FakeAX("AXGroup", kids: [pageSecure]), alert])
        for (sheet, label) in [(alert, "Alert"), (save, "Save")] {
            require(!isCredentialSheet(sheet, probe), "\(label) sheet is ordinary")
        }
        require(credentialSheet(containing: ok, probe) == nil && credentialSheet(containing: saveName, probe) == nil, "ordinary sheet controls stay operable")
        require(!isCredentialSheet(window, probe) && credentialSheet(containing: pageSecure, probe) == nil, "standard window keeps only the secure-field guard")

        let signIn = FakeAX("AXButton")
        let login = FakeAX("AXSheet", kids: [FakeAX("AXGroup", kids: [FakeAX("AXTextField"), FakeAX("AXSecureTextField")]), signIn])
        require(isCredentialSheet(login, probe) && credentialSheet(containing: signIn, probe) === login, "sheet with secure field is a credential sheet")
        require(isCredentialSheet(FakeAX("AXSheet", kids: [FakeAX("AXTextField", "AXSecureTextField")]), probe), "secure subrole marks credential sheet")
        require(isCredentialSheet(FakeAX("AXWindow", "AXDialog", kids: [FakeAX("AXSecureTextField")]), probe), "dialog window with secure field")
        require(isCredentialSheet(FakeAX("AXSheet", id: "LAAuthenticationSheet"), probe), "authentication identifier marks credential sheet")
        require(!isCredentialSheet(FakeAX("AXSheet", id: "ExportOptionsSheet"), probe), "unrelated identifier stays ordinary")
        let nestedButton = FakeAX("AXButton")
        let dialog = FakeAX("AXWindow", "AXDialog", kids: [FakeAX("AXSecureTextField"), FakeAX("AXSheet", kids: [nestedButton])])
        require(credentialSheet(containing: nestedButton, probe) === dialog, "ordinary sheet nested in credential dialog stays blocked")
        print("PASS credential sheets detected; Alert, Save and standard windows stay ordinary")
    }

    static func checkCredentialSheetInput() {
        let session = Session(app: .current), me = session.app.processIdentifier
        // Fake nodes are app elements of unused negative PIDs, matched by CFEqual (AXUIElementGetPid rejects them).
        struct Node { let role: String; var parent: pid_t?; var kids: [pid_t] = [] }
        let tree: [pid_t: Node] = [
            -11: Node(role: "AXSheet", parent: nil, kids: [-12, -13, -14]), -12: Node(role: "AXButton", parent: -11),
            -13: Node(role: "AXSecureTextField", parent: -11), -14: Node(role: "AXTextField", parent: -11),
            -20: Node(role: "AXSheet", parent: nil, kids: [-21, -22]), -21: Node(role: "AXTextField", parent: -20),
            -22: Node(role: "AXButton", parent: -20),
        ]
        func ax(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }
        func mock(focus: pid_t) -> (AXUIElement, String) -> CFTypeRef? {
            return { node, attribute in
                if CFEqual(node, session.root) || CFEqual(node, ax(me)) { return attribute == kAXFocusedUIElementAttribute ? ax(focus) : nil }
                guard let n = tree.first(where: { CFEqual(node, ax($0.key)) })?.value else { return nil }
                switch attribute {
                case kAXRoleAttribute: return n.role as CFString
                case kAXParentAttribute: return n.parent.map(ax)
                case kAXChildrenAttribute: return n.kids.map(ax) as CFArray
                default: return nil
                }
            }
        }
        session.elementByID = [0: ax(-12), 1: ax(-22)]
        for type in ["click", "perform", "set_value", "scroll"] {
            expectError("credential or authentication sheet") {
                _ = try run(["type": type, "element": 0, "action": "AXPress", "text": "x"], session: session, readAX: mock(focus: -14))
            }
        }
        for action in [["type": "type_text", "text": "x"], ["type": "press_key", "key": "x"]] {
            expectError("credential or authentication sheet") { _ = try run(action, session: session, readAX: mock(focus: -14)) }
        }
        expectError("Unknown key") { _ = try run(["type": "press_key", "key": "invalid-key"], session: session, readAX: mock(focus: -21)) }
        print("PASS click, perform, set_value and keyboard refuse credential sheets before dispatch; ordinary sheet keys pass the guard")
    }

    static func checkAuthorizationReply() throws {
        let id = UUID(), lease = MockBroker().lease, subject = "dev.example.Editor"
        let authorization: [String: Any] = [
            "leaseId": lease.leaseID.uuidString, "kind": "mac_ui_app", "subject": subject.uppercased(),
            "operation": "observe_and_act", "parametersDigest": lease.parametersDigest,
            "expiresAt": "2099-01-01T00:00:00Z", "remainingUses": 1, "authMethod": "localBiometric",
        ]
        var reply: [String: Any] = ["id": id.uuidString, "ok": true, "exitCode": 0, "actionAuthorized": authorization]
        func decode(_ envelope: [String: Any]) throws -> AppApprovalDecision {
            try RemoteSudoBrokerClient.authorizationResult(JSONSerialization.data(withJSONObject: envelope), requestID: id,
                                                         subject: subject, parametersDigest: lease.parametersDigest)
        }
        require(try decode(reply) == .remoteApproved(lease), "valid authorization with subject case folded")
        for (field, invalid, error) in [
            ("id", UUID().uuidString as Any, "unexpected request ID"), ("ok", false, "invalid status"),
            ("exitCode", 5, "invalid status"), ("actionAuthorized", NSNull(), "matching the request"),
        ] {
            var malformed = reply
            malformed[field] = invalid
            expectError(error) { _ = try decode(malformed) }
        }
        for field in ["id", "ok", "exitCode"] {
            var malformed = reply
            malformed.removeValue(forKey: field)
            expectError("malformed") { _ = try decode(malformed) }
        }
        print("PASS wire success requires matching request ID, explicit ok and zero exitCode")

        for (field, invalid, error) in [
            ("leaseId", "invalid UUID" as Any, "malformed"), ("expiresAt", "invalid date", "malformed"),
            ("expiresAt", "2000-01-01T00:00:00Z", "matching the request"), ("authMethod", " \n", "matching the request"),
            ("kind", "agent_tool", "matching the request"), ("subject", "dev.example.Other", "matching the request"),
            ("operation", "observe", "matching the request"), ("parametersDigest", "wrong", "matching the request"),
            ("remainingUses", 0, "matching the request"),
        ] {
            var invalidAuthorization = authorization
            invalidAuthorization[field] = invalid
            reply["actionAuthorized"] = invalidAuthorization
            expectError(error) { _ = try decode(reply) }
        }
        for field in authorization.keys {
            var incompleteAuthorization = authorization
            incompleteAuthorization.removeValue(forKey: field)
            reply["actionAuthorized"] = incompleteAuthorization
            expectError("malformed") { _ = try decode(reply) }
        }
        print("PASS authorize_action validates lease UUID, expiration, auth method, uses and all scope fields")
    }

    static func checkBrokerFailures() throws {
        let id = UUID(), subject = "dev.example.Editor"
        func decode(
            _ code: String, _ message: String, codeField: String = "error", ok: Bool = false, exitCode: Int = 5
        ) throws -> AppApprovalDecision {
            let reply: [String: Any] = [
                "id": id.uuidString, "ok": ok, "exitCode": exitCode,
                "error": ["ok": false, codeField: code, "message": message, "keys": [], "next_action": ""],
            ]
            return try RemoteSudoBrokerClient.authorizationResult(JSONSerialization.data(withJSONObject: reply), requestID: id,
                                                                subject: subject, parametersDigest: "fixture-digest")
        }
        require(try decode("approval_denied", "User declined") == .remoteDenied, "explicit user denial")
        require(try decode("lease_denied", "'\(subject)' is a protected system or approval app and cannot be automated.")
                == .remoteProtectedTarget, "protected target refusal")
        expectError("(lease_denied): Lease scope mismatch") { _ = try decode("lease_denied", "Lease scope mismatch") }
        expectError("malformed") { _ = try decode("approval_denied", "User declined", codeField: "code") }
        expectError("invalid status") { _ = try decode("approval_denied", "User declined", ok: true, exitCode: 0) }
        print("PASS error.error distinguishes user denial, lease denial and protected targets")
    }

    static func checkConsumptionWire() throws {
        let id = UUID(), lease = MockBroker().lease, subject = "dev.example.Editor"
        let frame = try RemoteSudoBrokerClient.consumptionFrame(requestID: id, lease: lease, subject: subject)
        let envelope = try JSONSerialization.jsonObject(with: frame.dropFirst(4)) as? [String: Any]
        let payload = envelope?["consumeAction"] as? [String: String]
        require(envelope?["id"] as? String == id.uuidString && envelope?["method"] as? String == "consume_action",
                "serialized consume_action envelope")
        require(payload == ["leaseId": lease.leaseID.uuidString, "kind": "mac_ui_app", "subject": subject,
                            "operation": "observe_and_act", "parametersDigest": lease.parametersDigest],
                "serialized consume_action binding")

        let receipt = ["leaseId": lease.leaseID.uuidString, "expiresAt": "2099-01-01T00:00:00Z"]
        var reply: [String: Any] = ["id": id.uuidString, "ok": true, "exitCode": 0, "actionConsumed": receipt]
        func consume() throws {
            try RemoteSudoBrokerClient.checkConsumption(JSONSerialization.data(withJSONObject: reply), requestID: id, leaseID: lease.leaseID)
        }
        try consume()
        for (field, invalid, error) in [
            ("leaseId", nil, "malformed"), ("leaseId", "bad UUID", "malformed"),
            ("leaseId", UUID().uuidString, "active app lease"), ("expiresAt", nil, "malformed"),
            ("expiresAt", "bad date", "malformed"), ("expiresAt", "2000-01-01T00:00:00Z", "active app lease"),
        ] {
            var invalidReceipt = receipt
            invalidReceipt[field] = invalid
            reply["actionConsumed"] = invalidReceipt
            expectError(error, consume)
        }
        reply.removeValue(forKey: "actionConsumed")
        expectError("active app lease", consume)
        reply["ok"] = false
        reply["exitCode"] = 5
        reply["error"] = ["error": "lease_revoked", "message": "Lease revoked"]
        expectError("(lease_revoked): Lease revoked", consume)
        print("PASS consume_action sends parametersDigest and requires a matching, unexpired lease receipt")
    }

    static func checkFrameLimit() throws {
        let limit = 2 * 1024 * 1024
        let payload = Data(repeating: 0x41, count: limit)
        let frame = try RemoteSudoBrokerClient.frame(payload)
        require(Array(frame.prefix(4)) == [0, 32, 0, 0] && frame.dropFirst(4) == payload,
                "exactly 2 MiB encodes with a big-endian length")
        require(try RemoteSudoBrokerClient.framePayloadSize(UInt32(limit).bigEndian) == limit,
                "exactly 2 MiB is accepted by receiver")
        for size in [0, limit + 1] {
            expectError("request has an invalid length") { _ = try RemoteSudoBrokerClient.frame(Data(count: size)) }
            expectError("reply has an invalid length") { _ = try RemoteSudoBrokerClient.framePayloadSize(UInt32(size).bigEndian) }
        }
        print("PASS both frame directions accept exactly 2 MiB and reject zero or oversized lengths")
    }

    static func checkRemoteLease(savedAllowList: URL) throws {
        let contents = "preexisting\n"
        try contents.write(to: savedAllowList, atomically: true, encoding: .utf8)
        let session = TestSession(), broker = MockBroker(), cancelled = DispatchSemaphore(value: 0)
        let id = "dev.example.Editor", key = id.lowercased()
        func save() { try! "unexpected write\n".write(to: savedAllowList, atomically: true, encoding: .utf8) }
        try approveApp("Editor", bundleID: id, session: session, sessionLabel: "self-check",
                       broker: { (broker, nil) }, allowed: { [] }, save: save, focusBusy: { false },
                       askLocal: { cancellation in
            cancellation.setHandler { cancelled.signal() }
            broker.localStarted.signal()
            while !cancellation.isCancelled { usleep(1_000) }
            return .always
        })
        require(cancelled.wait(timeout: .now() + 1) == .success, "remote success closes the local prompt")
        require(session.remoteLeases[key] == broker.lease && session.approvedApps.isEmpty, "remote grant stored only as a lease")
        require(broker.consumed == [broker.lease], "initial use also consumes the lease")
        require(try String(contentsOf: savedAllowList, encoding: .utf8) == contents, "remote grant left always-allow.txt intact")
        print("PASS remote approval consumes and caches its lease without writing always-allow.txt")

        try approveApp("Editor", bundleID: id, session: session, sessionLabel: "self-check",
                       broker: { (broker, nil) }, allowed: { [] }, save: save, focusBusy: { false },
                       askLocal: { _ in fatalError("an active remote lease reopened approval") })
        require(broker.consumed == [broker.lease, broker.lease], "subsequent use consumes the same digest")
        print("PASS initial and cached lease uses pass the same parametersDigest")

        for localGrant in [true, false] {
            session.approvedApps = localGrant ? [key] : []
            try approveApp("Editor", bundleID: id, session: session, sessionLabel: "self-check",
                           broker: { fatalError("a local grant checked the broker") },
                           allowed: { localGrant ? [] : [key] }, save: save, focusBusy: { false },
                           askLocal: { _ in fatalError("a local grant opened a dialog") })
        }
        require(broker.consumed.count == 2 && session.remoteLeases[key] == broker.lease, "local grants leave leases unused")
        print("PASS session and saved allowlists take precedence over an unavailable broker")

        broker.revoked = true
        expectError("lease was cleared") {
            try approveApp("Editor", bundleID: id, session: session, sessionLabel: "self-check",
                           broker: { (broker, nil) }, allowed: { [] },
                           save: save, focusBusy: { false }, askLocal: { _ in fatalError("revocation fell back to dialog") })
        }
        require(broker.consumed.count == 3 && session.remoteLeases.isEmpty, "revoked lease rejected and removed")
        print("PASS revoked lease fails and clears when no local grant applies")
    }

    static func checkRace() throws {
        let cases: [(AppApprovalDecision, Bool)] = [
            (.accept, true), (.always, true), (.decline, true), (.remoteApproved(MockBroker().lease), false),
            (.remoteDenied, false), (.remoteProtectedTarget, false),
        ]
        for (decision, localWins) in cases {
            let loserReady = DispatchSemaphore(value: 0), loserCancelled = DispatchSemaphore(value: 0)
            let winner = { (_: ApprovalCancellation) -> AppApprovalDecision? in
                require(loserReady.wait(timeout: .now() + 1) == .success, "loser started")
                return decision
            }
            let loser = { (cancellation: ApprovalCancellation) -> AppApprovalDecision? in
                cancellation.setHandler { loserCancelled.signal() }
                loserReady.signal()
                while !cancellation.isCancelled { usleep(1_000) }
                return localWins ? .remoteDenied : .always
            }
            let result = try raceAppApproval(local: localWins ? winner : loser, remote: localWins ? loser : winner,
                                             isCancelled: { false })
            require(result == decision, "first terminal decision wins")
            require(loserCancelled.wait(timeout: .now() + 1) == .success, "losing channel cancelled")
        }
        let unavailable = try raceAppApproval(local: { _ in .accept }, remote: { _ in nil }, isCancelled: { false })
        require(unavailable == .accept, "unavailable remote channel cannot decide")

        let opened = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0), flag = CancellationFlag()
        let blocked = { (cancellation: ApprovalCancellation) -> AppApprovalDecision? in
            cancellation.setHandler { stopped.signal() }
            opened.signal()
            while !cancellation.isCancelled { usleep(1_000) }
            return .accept
        }
        DispatchQueue.global().async {
            for _ in 0..<2 { require(opened.wait(timeout: .now() + 1) == .success, "both channels launched") }
            flag.cancel()
        }
        expectError("cancelled or the session disconnected", reason: .cancelled) {
            _ = try raceAppApproval(local: blocked, remote: blocked, isCancelled: { flag.isCancelled })
        }
        for _ in 0..<2 { require(stopped.wait(timeout: .now() + 1) == .success, "session cancellation stopped both channels") }
        print("PASS local and remote terminal decisions cancel the loser, and session cancellation stops both")
    }

    static func checkLocalOnlyTimeout() {
        expectError("did not allow", reason: .approvalDenied) {
            try approveApp("Editor", bundleID: nil, session: TestSession(), sessionLabel: "self-check",
                           broker: { (nil, nil) }, allowed: { [] }, save: { fatalError("denial persisted") },
                           focusBusy: { false }, askLocal: { _ in .decline })
        }
        expectError("ad-hoc signed", reason: .approvalTimeout) {
            try approveApp("Editor", bundleID: nil, session: TestSession(), sessionLabel: "self-check",
                           broker: { (nil, "Remote approval is disabled because mac-cu is ad-hoc signed.") },
                           allowed: { [] }, save: { fatalError("local timeout persisted an approval") },
                           focusBusy: { false }, askLocal: { _ in nil })
        }
        print("PASS local-only timeout explains why the remote broker is disabled")
    }

    static func checkSocketPin(_ scratch: URL) throws {
        let file = scratch.appendingPathComponent("regular")
        try Data().write(to: file)
        let link = scratch.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: scratch)
        for invalid in [file, link, link.appendingPathComponent("ipc.sock")] {
            expectError("unexpected type or owner") { try RemoteSudoBrokerClient(socketURL: invalid).checkSocketPath() }
        }
        let path = scratch.appendingPathComponent("ipc.sock")
        var address = sockaddr_un()
        let chars = path.path.utf8CString
        require(chars.count <= MemoryLayout.size(ofValue: address.sun_path), "test socket path fits")
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: chars.map(UInt8.init(bitPattern:))) }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        require(listener >= 0, "create test listener")
        defer { close(listener) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        require(bound == 0 && listen(listener, 1) == 0, "bind test listener")
        let broker = RemoteSudoBrokerClient(socketURL: path)
        try broker.checkSocketPath()
        let socketLink = scratch.appendingPathComponent("linked.sock")
        try FileManager.default.createSymbolicLink(at: socketLink, withDestinationURL: path)
        expectError("unexpected type or owner") { try RemoteSudoBrokerClient(socketURL: socketLink).checkSocketPath() }
        expectError("required signing identity") {
            _ = try broker.authorizeAction(subject: "dev.example.Editor", sessionLabel: "self-check", isCancelled: { false })
        }
        let peer = accept(listener, nil, nil)
        require(peer >= 0, "accepted test connection")
        defer { close(peer) }
        var byte: UInt8 = 0
        require(recv(peer, &byte, 1, MSG_DONTWAIT) == 0, "no request sent to unpinned peer")
        print("PASS wrong path types, symlinks and unpinned same-user socket rejected before sending data")
    }
}
