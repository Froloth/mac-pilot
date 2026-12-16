// Headless checks for Companion Protocol v1: canonical encoding, strict decoding, framing, privacy projection, scope
// reduction, peer policy, and a real socketpair/listener publisher (non-blocking writes, backpressure, disconnects).
// Links only CompanionProtocol.swift and CompanionPublisher.swift. Never touches the installed daemon or its sockets:
// the listener check binds under a fresh temporary directory. Optional argument: the mac-cu-src directory for a source scan.
import CoreGraphics
import Darwin
import Foundation

@main
struct CompanionSelfcheck {
    static var checks = 0
    static func expect(_ condition: Bool, _ label: String, file: StaticString = #fileID, line: UInt = #line) {
        guard condition else { fatalError("FAIL \(label) (\(file):\(line))") }
        checks += 1
    }
    static func expectThrows(_ label: String, _ expected: CompanionProtocolError? = nil, _ body: () throws -> Void) {
        do { try body(); expect(false, label + " should throw") }
        catch let e as CompanionProtocolError { expect(expected == nil || e == expected, label + " threw \(e)") }
        catch { expect(false, label + " threw \(error)") }
    }

    static let epoch = "00000000-0000-4000-8000-000000000001"

    static func main() {
        goldenVectors()
        strictDecoding()
        framing()
        privacyProjection()
        reduction()
        peerPolicy()
        bridgeInert()
        socketPublisher()
        listener()
        if CommandLine.arguments.count > 1 { sourceScan(CommandLine.arguments[1]) }
        print("PASS companion protocol: \(checks) checks")
    }

    // MARK: Encoding

    static func text(_ s: CompanionSnapshot) -> String { String(decoding: try! s.encoded(), as: UTF8.self) }

    static func goldenVectors() {
        let idle = CompanionSnapshot(state: .idle, epoch: epoch, seq: 1, issuedMs: 1000)
        expect(text(idle) == #"{"avoid":[],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":1000,"mode":"idle","outcome":"none","primaryHeight":0,"queued":false,"risk":"none","seq":1,"space":"cg-global-pt-v1","ttlMs":0,"v":1}"#, "golden idle")

        var op = CompanionActivityState(mode: .operating, risk: .caution, queued: true)
        op.avoid = [CompanionRect(x: 100, y: 200, width: 800, height: 600)]; op.primaryHeight = 982
        expect(text(CompanionSnapshot(state: op, epoch: epoch, seq: 2, issuedMs: 2000)) == #"{"avoid":[[100,200,800,600]],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":2000,"mode":"operating","outcome":"none","primaryHeight":982,"queued":true,"risk":"caution","seq":2,"space":"cg-global-pt-v1","ttlMs":3000,"v":1}"#, "golden operating")

        var tutor = CompanionActivityState(mode: .tutor)
        tutor.tutor = CompanionTutorSummary(tone: .verified, stepVerified: true, completed: false, resolution: .focused, current: 2, total: 4)
        tutor.avoid = [CompanionRect(x: 100, y: 200, width: 800, height: 600), CompanionRect(x: 920, y: 240, width: 320, height: 280)]
        tutor.primaryHeight = 982
        expect(text(CompanionSnapshot(state: tutor, epoch: epoch, seq: 3, issuedMs: 3000)) == #"{"avoid":[[100,200,800,600],[920,240,320,280]],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":3000,"mode":"tutor","outcome":"none","primaryHeight":982,"queued":false,"risk":"none","seq":3,"space":"cg-global-pt-v1","ttlMs":3000,"tutor":{"completed":false,"current":2,"resolution":"focused","stepVerified":true,"tone":"verified","total":4},"v":1}"#, "golden tutor")

        expect(text(CompanionSnapshot(state: CompanionActivityState(mode: .approval), epoch: epoch, seq: 4, issuedMs: 4000)) == #"{"avoid":[],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":4000,"mode":"approval","outcome":"none","primaryHeight":0,"queued":false,"risk":"none","seq":4,"space":"cg-global-pt-v1","ttlMs":3000,"v":1}"#, "golden approval")

        expect(text(CompanionSnapshot(state: CompanionActivityState(outcome: .completed), epoch: epoch, seq: 5, issuedMs: 5000)) == #"{"avoid":[],"epoch":"00000000-0000-4000-8000-000000000001","issuedMs":5000,"mode":"idle","outcome":"completed","primaryHeight":0,"queued":false,"risk":"none","seq":5,"space":"cg-global-pt-v1","ttlMs":3000,"v":1}"#, "golden outcome pulse")

        expect([UInt8](try! CompanionFraming.frame(idle.encoded()).prefix(4)) == [0, 0, 0, 0xCB], "framed idle length 203")
        expect(CompanionSnapshot(state: .idle, epoch: epoch.lowercased(), seq: 1, issuedMs: 0).epoch == epoch, "epoch normalized to uppercase")
        for s in [idle, CompanionSnapshot(state: op, epoch: epoch, seq: 2, issuedMs: 2000), CompanionSnapshot(state: tutor, epoch: epoch, seq: 3, issuedMs: 3000)] {
            expect((try? CompanionSnapshot.decode(s.encoded())) == s, "round trip \(s.state.mode)")
        }
        let r = CompanionRect(covering: CGRect(x: 10.4, y: 20.6, width: 100.2, height: 50))
        expect(r == CompanionRect(x: 10, y: 20, width: 101, height: 51), "outward snap \(String(describing: r))")
        expect(CompanionRect(covering: CGRect(x: 0, y: 0, width: 0, height: 10)) == nil, "empty rect dropped")
        expect(CompanionRect(covering: CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10)) == nil, "NaN rect dropped")
        expect(CompanionRect(covering: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 10)) == nil, "infinite rect dropped")
        expect(CompanionSnapshot.number(-12) == "-12" && CompanionSnapshot.number(0.5) == "0.5", "number formatting")
        expectThrows("seq 0", .invalidValue("seq")) { _ = try CompanionSnapshot(state: .idle, epoch: epoch, seq: 0, issuedMs: 1).encoded() }
        expectThrows("bad epoch", .invalidValue("epoch")) { _ = try CompanionSnapshot(state: .idle, epoch: "x\"y", seq: 1, issuedMs: 1).encoded() }
        var raw = CompanionSnapshot(state: .idle, epoch: epoch, seq: 1, issuedMs: 1)
        raw.state = CompanionActivityState(mode: .protected, risk: .caution)
        expectThrows("encoder refuses unprojected state", .privacyViolation("state is not projected")) { _ = try raw.encoded() }
    }

    // MARK: Decoding

    static func json(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) }
    static var base: [String: Any] {
        ["v": 1, "epoch": epoch, "seq": 7, "issuedMs": 99, "ttlMs": 0, "mode": "idle", "risk": "none", "queued": false,
         "outcome": "none", "space": "cg-global-pt-v1", "primaryHeight": 0, "avoid": [[Double]]()]
    }
    static func decodes(_ change: (inout [String: Any]) -> Void) -> Bool {
        var o = base; change(&o); return (try? CompanionSnapshot.decode(json(o))) != nil
    }

    static func strictDecoding() {
        expect(decodes { _ in }, "base decodes")
        // Reordered keys and whitespace are accepted.
        let spaced = #"{ "v" : 1, "space":"cg-global-pt-v1", "seq":7, "risk":"none", "queued":false, "primaryHeight":0, "outcome":"none", "mode":"idle", "issuedMs":99, "epoch":"00000000-0000-4000-8000-000000000001", "avoid":[], "ttlMs":0 }"#
        expect((try? CompanionSnapshot.decode(Data(spaced.utf8))) != nil, "any key order")
        expectThrows("unknown key", .unknownKey("app")) { var o = base; o["app"] = "CANARY"; _ = try CompanionSnapshot.decode(json(o)) }
        for key in ["title", "bundleID", "pid", "url", "session", "goal", "text"] {
            expect(!decodes { $0[key] = "CANARY" }, "rejects \(key)")
        }
        for key in ["v", "epoch", "seq", "issuedMs", "ttlMs", "mode", "risk", "queued", "outcome", "space", "primaryHeight", "avoid"] {
            expectThrows("missing \(key)", .missingKey(key)) { var o = base; o[key] = nil; _ = try CompanionSnapshot.decode(json(o)) }
        }
        expect(!decodes { $0["v"] = 2 }, "v 2")
        expect(!decodes { $0["v"] = true }, "v bool")
        expect(!decodes { $0["seq"] = 0 }, "seq 0")
        expect(!decodes { $0["seq"] = -1 }, "seq negative")
        expect(!decodes { $0["seq"] = 1.5 }, "seq fraction")
        expect(!decodes { $0["seq"] = "7" }, "seq string")
        expect(!decodes { $0["queued"] = 0 }, "queued number")
        expect(!decodes { $0["mode"] = "busy" }, "unknown mode")
        expect(!decodes { $0["outcome"] = "done" }, "unknown outcome")
        expect(!decodes { $0["risk"] = "high" }, "unknown risk")
        expect(!decodes { $0["space"] = "appkit" }, "space")
        expect(!decodes { $0["epoch"] = "not-a-uuid" }, "epoch")
        expect(!decodes { $0["ttlMs"] = 3000 }, "idle ttl must be 0")
        expect(!decodes { $0["mode"] = "operating" }, "active ttl must be 3000")
        expect(decodes { $0["mode"] = "operating"; $0["ttlMs"] = 3000 }, "active ttl 3000")
        let active: (inout [String: Any]) -> Void = { $0["mode"] = "operating"; $0["ttlMs"] = 3000 }
        expect(!decodes { active(&$0); $0["avoid"] = [[0, 0, 10, 10]] }, "avoid needs primaryHeight")
        expect(!decodes { active(&$0); $0["primaryHeight"] = 900 }, "primaryHeight without avoid")
        expect(decodes { active(&$0); $0["avoid"] = [[0, 0, 10, 10]]; $0["primaryHeight"] = 900 }, "avoid with height")
        expect(decodes { active(&$0); $0["avoid"] = [[-1440.5, -30, 10, 10]]; $0["primaryHeight"] = 900 }, "negative and fractional origin")
        expect(!decodes { active(&$0); $0["avoid"] = [[0, 0, 0, 10]]; $0["primaryHeight"] = 900 }, "zero width")
        expect(!decodes { active(&$0); $0["avoid"] = [[0, 0, 10, -1]]; $0["primaryHeight"] = 900 }, "negative height")
        expect(!decodes { active(&$0); $0["avoid"] = [[0, 0, 10]]; $0["primaryHeight"] = 900 }, "three numbers")
        expect(!decodes { active(&$0); $0["avoid"] = [[0, 0, "10", 10]]; $0["primaryHeight"] = 900 }, "string coordinate")
        expect(!decodes { active(&$0); $0["avoid"] = Array(repeating: [0, 0, 10, 10], count: 9); $0["primaryHeight"] = 900 }, "nine rects")
        for mode in ["idle", "queued", "observing"] {
            expect(!decodes { $0["mode"] = mode; $0["ttlMs"] = mode == "idle" ? 0 : 3000; $0["avoid"] = [[0, 0, 10, 10]]; $0["primaryHeight"] = 900 }, "\(mode) carries no geometry")
        }
        let tutor: [String: Any] = ["tone": "active", "stepVerified": false, "completed": false, "resolution": "focused", "current": 1, "total": 3]
        expect(decodes { $0["mode"] = "tutor"; $0["ttlMs"] = 3000; $0["tutor"] = tutor }, "tutor decodes")
        expect(!decodes { $0["mode"] = "tutor"; $0["ttlMs"] = 3000 }, "tutor mode needs tutor")
        expect(!decodes { $0["tutor"] = tutor }, "tutor outside tutor mode")
        expect(!decodes { $0["mode"] = "tutor"; $0["ttlMs"] = 3000; $0["tutor"] = tutor.merging(["title": "CANARY"]) { a, _ in a } }, "tutor copy rejected")
        expect(!decodes { $0["mode"] = "tutor"; $0["ttlMs"] = 3000; $0["tutor"] = tutor.merging(["current": 4]) { $1 } }, "current > total")
        expect(!decodes { $0["mode"] = "tutor"; $0["ttlMs"] = 3000; $0["tutor"] = tutor.merging(["current": 0]) { $1 } }, "current 0")
        expect(!decodes { $0["mode"] = "tutor"; $0["ttlMs"] = 3000; $0["tutor"] = tutor.merging(["tone": "protected"]) { $1 } }, "protected tutor tone")
        for mode in ["protected", "approval"] {
            expect(decodes { $0["mode"] = mode; $0["ttlMs"] = 3000 }, "\(mode) decodes")
            expect(!decodes { $0["mode"] = mode; $0["ttlMs"] = 3000; $0["risk"] = "caution" }, "\(mode) risk")
            expect(!decodes { $0["mode"] = mode; $0["ttlMs"] = 3000; $0["queued"] = true }, "\(mode) queued")
            expect(!decodes { $0["mode"] = mode; $0["ttlMs"] = 3000; $0["avoid"] = [[0, 0, 10, 10]]; $0["primaryHeight"] = 900 }, "\(mode) geometry")
        }
        expectThrows("not an object", .invalidJSON) { _ = try CompanionSnapshot.decode(Data("[1]".utf8)) }
        expectThrows("oversized payload", .invalidLength(4097)) { _ = try CompanionSnapshot.decode(Data(repeating: 0x20, count: 4097)) }

        var gate = CompanionSequenceGate()
        let s = { (e: String, n: UInt64) in CompanionSnapshot(state: .idle, epoch: e, seq: n, issuedMs: 0) }
        expect(gate.accept(s(epoch, 5)) && gate.accept(s(epoch, 6)), "increasing seq")
        expect(!gate.accept(s(epoch, 6)) && !gate.accept(s(epoch, 2)), "repeat or older seq rejected")
        expect(gate.accept(s("00000000-0000-4000-8000-000000000002", 1)), "new epoch restarts")
    }

    // MARK: Framing

    static func framing() {
        let payload = Data(repeating: 0x41, count: 4096)
        let framed = try! CompanionFraming.frame(payload)
        expect(framed.count == 4100 && [UInt8](framed.prefix(4)) == [0, 0, 0x10, 0], "4096 framed big-endian")
        expectThrows("4097 rejected", .invalidLength(4097)) { _ = try CompanionFraming.frame(Data(count: 4097)) }
        expectThrows("empty rejected", .invalidLength(0)) { _ = try CompanionFraming.frame(Data()) }
        let a = try! CompanionFraming.frame(Data("{\"a\":1}".utf8)), b = try! CompanionFraming.frame(Data("{}".utf8))
        var decoder = CompanionFrameDecoder()
        let joined = a + b
        var got: [Data] = []
        for byte in joined { got += try! decoder.append(Data([byte])) }
        expect(got == [Data("{\"a\":1}".utf8), Data("{}".utf8)], "byte-at-a-time reassembly")
        var bad = CompanionFrameDecoder()
        expectThrows("header 4097", .invalidLength(4097)) { _ = try bad.append(Data([0, 0, 0x10, 0x01])) }
        var zero = CompanionFrameDecoder()
        expectThrows("header 0", .invalidLength(0)) { _ = try zero.append(Data([0, 0, 0, 0])) }
        // The largest legal state is far below the limit.
        var big = CompanionActivityState(mode: .operating, risk: .caution, queued: true, outcome: .killswitch)
        big.avoid = (0..<8).map { CompanionRect(x: -999_999, y: -999_999.5, width: 999_999.25, height: 999_999.75 + Double($0)) }
        big.primaryHeight = 999_999.5
        let bytes = try! CompanionSnapshot(state: big, epoch: epoch, seq: UInt64(Int64.max), issuedMs: UInt64(Int64.max)).encoded()
        expect(bytes.count < 1024, "largest state \(bytes.count) bytes")
    }

    // MARK: Privacy

    static let allowedStrings: Set<String> = Set(CompanionMode.allCases.map(\.rawValue) + CompanionRisk.allCases.map(\.rawValue)
        + CompanionOutcome.allCases.map(\.rawValue) + CompanionTutorTone.allCases.map(\.rawValue)
        + CompanionTutorResolution.allCases.map(\.rawValue) + [CompanionWire.space, epoch])

    static func strings(in value: Any) -> [String] {
        if let s = value as? String { return [s] }
        if let a = value as? [Any] { return a.flatMap(strings) }
        if let o = value as? [String: Any] { return o.values.flatMap(strings) }
        return []
    }

    static func privacyProjection() {
        let rect = CompanionRect(x: 1, y: 2, width: 3, height: 4)
        let summary = CompanionTutorSummary(tone: .active, stepVerified: false, completed: false, resolution: .focused, current: 1, total: 2)
        var reached = Set<CompanionMode>()
        for mode in CompanionMode.allCases {
            for outcome in CompanionOutcome.allCases {
                for risk in CompanionRisk.allCases {
                    for tone in CompanionTutorTone.allCases {
                        var s = CompanionActivityState(mode: mode, risk: risk, queued: true, outcome: outcome)
                        s.tutor = CompanionTutorSummary(tone: tone, stepVerified: true, completed: true, resolution: .offscreen, current: 2, total: 2)
                        s.avoid = [rect]; s.primaryHeight = 900
                        let snap = CompanionSnapshot(state: s, epoch: epoch, seq: 1, issuedMs: 1)
                        let data = try! snap.encoded()
                        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
                        let keys = Set(object.keys)
                        expect(keys.isSubset(of: CompanionWire.keys), "whitelisted keys")
                        expect(keys.contains("tutor") == (snap.state.mode == .tutor), "tutor key only in tutor mode")
                        expect(strings(in: object).allSatisfy(allowedStrings.contains), "only vocabulary strings")
                        let p = snap.state
                        reached.insert(p.mode)
                        if p.mode.isSealed {
                            expect(p.avoid.isEmpty && p.primaryHeight == 0 && p.risk == .none && !p.queued && p.tutor == nil, "\(mode)/\(tone) sealed")
                            expect(!String(decoding: data, as: UTF8.self).contains("\"tutor\""), "sealed has no tutor bytes")
                        }
                        if mode == .tutor && tone == .protected { expect(p.mode == .protected, "protected-tone tutor becomes protected") }
                        expect((try? CompanionSnapshot.decode(data)) == snap, "projected state round trips")
                    }
                }
            }
        }
        expect(reached == Set(CompanionMode.allCases), "every mode reachable")

        // Reducer: a protected-surface tutor never leaks geometry or counts, even beside an operating scope.
        var r = CompanionActivityReducer()
        r.enter(.init(rawValue: 1), CompanionScope(mode: .tutor, avoid: [rect], primaryHeight: 900, tutor: summary, protectedSurface: true))
        r.enter(.init(rawValue: 2), CompanionScope(mode: .operating, risk: .caution, avoid: [rect], primaryHeight: 900))
        r.queued = true
        let p = r.state(nowMs: 0)
        expect(p == CompanionActivityState(mode: .protected), "protected surface seals everything: \(p)")
        r.exit(.init(rawValue: 1), nowMs: 0)
        expect(r.state(nowMs: 0).mode == .operating && r.state(nowMs: 0).avoid == [rect] && r.state(nowMs: 0).queued, "operating after tutor ends")
        r.enter(.init(rawValue: 3), CompanionScope(mode: .approval, avoid: [rect], primaryHeight: 900))
        expect(r.state(nowMs: 0) == CompanionActivityState(mode: .approval), "approval seals")
    }

    // MARK: Reduction

    static func reduction() {
        let a = CompanionRect(x: 0, y: 0, width: 10, height: 10), b = CompanionRect(x: 50, y: 50, width: 10, height: 10)
        let t = { CompanionScopeToken(rawValue: $0) }
        var r = CompanionActivityReducer()
        expect(r.state(nowMs: 0) == .idle && r.state(nowMs: 0).ttlMs == 0, "idle ttl 0")
        r.queued = true
        expect(r.state(nowMs: 0).mode == .queued && r.state(nowMs: 0).ttlMs == 3000, "queued only")
        r.queued = false
        r.enter(t(1), CompanionScope(mode: .observing))
        r.enter(t(2), CompanionScope(mode: .operating, avoid: [a], primaryHeight: 900))
        r.enter(t(3), CompanionScope(mode: .foreground, avoid: [b], primaryHeight: 900))
        expect(r.state(nowMs: 0).mode == .foreground && r.state(nowMs: 0).avoid == [b, a], "foreground wins, winner geometry first")
        r.exit(t(3), nowMs: 0)
        expect(r.state(nowMs: 0).mode == .operating && r.state(nowMs: 0).avoid == [a], "operating after foreground")
        // An earlier op finishing late never clears a newer one.
        r.enter(t(4), CompanionScope(mode: .operating, avoid: [b], primaryHeight: 900))
        r.exit(t(2), outcome: .completed, nowMs: 10)
        let s = r.state(nowMs: 10)
        expect(s.mode == .operating && s.avoid == [b] && s.outcome == .completed, "newer op survives older exit")
        expect(!r.exit(t(2), outcome: .failed, nowMs: 11) && r.state(nowMs: 11).outcome == .completed, "double exit is a no-op")
        expect(!r.exit(t(99), outcome: .killswitch, nowMs: 11) && r.state(nowMs: 11).outcome == .completed, "unknown token no-op")
        expect(!r.exit(.inert, outcome: .failed, nowMs: 11), "inert token")
        r.exit(t(4), nowMs: 12)
        expect(r.state(nowMs: 12).mode == .observing, "observing remains")
        r.exit(t(1), nowMs: 12)
        expect(r.state(nowMs: 12) == CompanionActivityState(outcome: .completed), "idle with pulse")
        expect(r.state(nowMs: 12).ttlMs == 3000, "outcome pulse ttl")
        expect(r.nextDeadline(nowMs: 12) == 10 + 1500, "pulse deadline")
        expect(r.state(nowMs: 1510).outcome == .none, "pulse ends after 1.5 s")
        // Outcome significance: takeover is not replaced by the failed act that follows it; killswitch replaces both.
        r.enter(t(5), CompanionScope(mode: .foreground)); r.enter(t(6), CompanionScope(mode: .operating))
        r.exit(t(5), outcome: .takeover, nowMs: 2000); r.exit(t(6), outcome: .failed, nowMs: 2001)
        expect(r.state(nowMs: 2001).outcome == .takeover, "takeover kept over failed")
        r.pulse(.killswitch, nowMs: 2002)
        expect(r.state(nowMs: 2002).outcome == .killswitch, "killswitch replaces takeover")
        r.pulse(.completed, nowMs: 4000)
        expect(r.state(nowMs: 4000).outcome == .completed, "after expiry any outcome")
        // Update by token; equal priority goes to the newest token; risk from any live non-sealed scope.
        r.enter(t(7), CompanionScope(mode: .operating, avoid: [a], primaryHeight: 900))
        r.enter(t(8), CompanionScope(mode: .operating, avoid: [b], primaryHeight: 900))
        expect(r.update(t(7)) { $0.risk = .caution } && r.state(nowMs: 4000).risk == .caution, "risk from older scope")
        expect(r.state(nowMs: 4000).avoid == [b, a], "newest equal-priority first")
        expect(!r.update(t(42)) { $0.risk = .caution }, "update unknown token")
        // Pulse scopes expire by themselves.
        r.enter(t(9), CompanionScope(mode: .protected, expiresMs: 5000))
        expect(r.state(nowMs: 4999).mode == .protected, "protected pulse")
        expect(r.state(nowMs: 5000).mode == .operating, "protected pulse expired")
        r.prune(nowMs: 5000)
        expect(r.scopes[9] == nil, "pruned")
        // At most eight rectangles; duplicates removed.
        var many = CompanionActivityReducer()
        many.enter(t(1), CompanionScope(mode: .foreground, avoid: (0..<12).map { CompanionRect(x: Double($0), y: 0, width: 1, height: 1) } + [a, a], primaryHeight: 900))
        expect(many.state(nowMs: 0).avoid.count == 8, "capped at eight")
        // Tutor priority sits between observing and operating.
        var tutor = CompanionActivityReducer()
        let summary = CompanionTutorSummary(tone: .warning, stepVerified: false, completed: false, resolution: .targetNotFound, current: 1, total: 1)
        tutor.enter(t(1), CompanionScope(mode: .tutor, avoid: [a], primaryHeight: 900, tutor: summary))
        tutor.enter(t(2), CompanionScope(mode: .observing))
        expect(tutor.state(nowMs: 0).mode == .tutor && tutor.state(nowMs: 0).tutor == summary, "tutor over observing")
        tutor.enter(t(3), CompanionScope(mode: .operating))
        expect(tutor.state(nowMs: 0).mode == .operating && tutor.state(nowMs: 0).tutor == nil && tutor.state(nowMs: 0).avoid == [a], "operating over tutor, tutor geometry kept")
        var invalid = CompanionActivityReducer()
        invalid.enter(t(1), CompanionScope(mode: .tutor, avoid: [a], primaryHeight: 900,
                                           tutor: CompanionTutorSummary(tone: .active, stepVerified: false, completed: false, resolution: .focused, current: 3, total: 2)))
        expect(invalid.state(nowMs: 0) == .idle, "invalid tutor summary is not published")
        expect(CompanionActivityState(mode: .operating, avoid: [a]).projected.avoid.isEmpty, "geometry without primaryHeight dropped")
    }

    // MARK: Peers

    static func peerPolicy() {
        let policy = CompanionPeerPolicy()
        let valid = CompanionPeerIdentity(uid: geteuid(), teamIdentifier: "HY47J4787Q", signingIdentifier: "com.froloth.pacepup", adHoc: false, appleAnchored: true)
        expect(policy.allows(valid), "valid PacePup accepted")
        var p = valid; p.uid = geteuid() &+ 1; expect(!policy.allows(p), "wrong uid")
        p = valid; p.teamIdentifier = "AAAAAAAAAA"; expect(!policy.allows(p), "wrong team")
        p = valid; p.teamIdentifier = nil; expect(!policy.allows(p), "no team")
        p = valid; p.signingIdentifier = "com.froloth.pacepup.helper"; expect(!policy.allows(p), "wrong identifier")
        p = valid; p.signingIdentifier = "dev.oozoofrog.RemoteSudoMac"; expect(!policy.allows(p), "other team app")
        p = valid; p.adHoc = true; expect(!policy.allows(p), "ad-hoc")
        p = valid; p.appleAnchored = false; expect(!policy.allows(p), "not Apple anchored")
        expect(!policy.allows(nil), "unknown peer")

        // The production reader on a real socketpair: this ad-hoc test binary is identified and refused.
        var fds: [Int32] = [0, 0]
        expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "socketpair")
        let me = CompanionCodeSigningPeerReader().identity(of: fds[0])
        expect(me?.uid == geteuid(), "real getpeereid uid")
        expect(me?.signingIdentifier != "com.froloth.pacepup", "test binary is not PacePup")
        expect(!policy.allows(me), "real unsigned/ad-hoc peer refused")
        close(fds[0]); close(fds[1])
    }

    static func bridgeInert() {
        let bridge = CompanionBridge.shared
        expect(!bridge.isRunning, "bridge not started in tests")
        let token = bridge.begin(.foreground, avoid: [CGRect(x: 0, y: 0, width: 10, height: 10)])
        expect(token == .inert, "inert token")
        bridge.update(token, risk: .caution); bridge.end(token, outcome: .failed); bridge.pulseProtected(); bridge.setQueued(true)
        bridge.setTutor(CompanionTutorSummary(tone: .active, stepVerified: false, completed: false, resolution: .focused, current: 1, total: 1),
                        protectedSurface: false, avoid: []); bridge.clearTutor(); bridge.stop()
        expect(!bridge.isRunning, "still inert")
    }

    // MARK: Sockets

    static func pair() -> (server: Int32, client: Int32) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { fatalError("socketpair") }
        var one: Int32 = 1
        setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fds[1], F_SETFL, fcntl(fds[1], F_GETFL) | O_NONBLOCK)
        return (fds[0], fds[1])
    }

    struct Received { var snapshots: [CompanionSnapshot] = []; var eof = false }

    /// Reads and decodes everything that arrives within `seconds` (stops early at EOF).
    static func read(_ fd: Int32, seconds: Double, until stop: ((Received) -> Bool)? = nil) -> Received {
        var out = Received(), decoder = CompanionFrameDecoder()
        let deadline = Date().addingTimeInterval(seconds)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while Date() < deadline {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&p, 1, 20)
            let n = recv(fd, &buffer, buffer.count, 0)
            if n == 0 { out.eof = true; return out }
            if n < 0 { if errno == EAGAIN || errno == EINTR { if let stop, stop(out) { return out }; continue }; out.eof = true; return out }
            for payload in try! decoder.append(Data(buffer[0..<n])) { out.snapshots.append(try! CompanionSnapshot.decode(payload)) }
            if let stop, stop(out) { return out }
        }
        return out
    }

    static func config(_ reader: @escaping (Int32) -> CompanionPeerIdentity?, stallMs: UInt64 = 2000, heartbeatMs: UInt64 = 1000) -> CompanionPublisher.Configuration {
        var c = CompanionPublisher.Configuration(socketURL: URL(fileURLWithPath: "/nonexistent/companion-v1.sock"))
        c.reader = CompanionClosurePeerReader(read: reader); c.stallTimeoutMs = stallMs; c.heartbeatIntervalMs = heartbeatMs
        return c
    }
    static let pacepup: (Int32) -> CompanionPeerIdentity? = { _ in
        CompanionPeerIdentity(uid: geteuid(), teamIdentifier: "HY47J4787Q", signingIdentifier: "com.froloth.pacepup", adHoc: false, appleAnchored: true)
    }
    static func wait(_ seconds: Double, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if condition() { return true }; usleep(10_000) }
        return condition()
    }

    static func socketPublisher() {
        let t = { CompanionScopeToken(rawValue: $0) }
        // Rejected peers are closed before any byte is sent.
        for (label, identity) in [("wrong team", CompanionPeerIdentity(uid: geteuid(), teamIdentifier: "X", signingIdentifier: "com.froloth.pacepup", adHoc: false, appleAnchored: true)),
                                  ("ad-hoc", CompanionPeerIdentity(uid: geteuid(), teamIdentifier: "HY47J4787Q", signingIdentifier: "com.froloth.pacepup", adHoc: true, appleAnchored: true))] {
            let pub = CompanionPublisher(config { _ in identity })
            let (server, client) = pair()
            pub.attach(server)
            let got = read(client, seconds: 2) { $0.eof }
            expect(got.eof && got.snapshots.isEmpty && pub.subscriberCount == 0, "\(label) peer closed without data")
            close(client); pub.stop()
        }

        // Accepted peer: the current snapshot arrives at once; transitions are immediate; heartbeat while non-idle.
        let pub = CompanionPublisher(config(pacepup, stallMs: 600, heartbeatMs: 200))
        let (server, client) = pair()
        var large: Int32 = 2 * 1024 * 1024
        setsockopt(server, SOL_SOCKET, SO_SNDBUF, &large, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(client, SOL_SOCKET, SO_RCVBUF, &large, socklen_t(MemoryLayout<Int32>.size))
        pub.attach(server)
        var got = read(client, seconds: 2) { !$0.snapshots.isEmpty }
        expect(got.snapshots.first?.state == .idle && got.snapshots.first?.ttlMs == 0 && pub.subscriberCount == 1, "initial idle snapshot")
        expect(got.snapshots.first?.epoch == pub.epoch.uppercased(), "publisher epoch")
        var gate = CompanionSequenceGate()
        for s in got.snapshots { expect(gate.accept(s), "seq increases") }
        let before = companionMonotonicMs()
        pub.mutate { r, _ in r.enter(t(1), CompanionScope(mode: .operating, avoid: [CompanionRect(x: 0, y: 0, width: 100, height: 100)], primaryHeight: 900)) }
        got = read(client, seconds: 2) { $0.snapshots.contains { $0.state.mode == .operating } }
        let op = got.snapshots.first { $0.state.mode == .operating }
        expect(op != nil && op!.ttlMs == 3000 && op!.issuedMs >= before, "operating published")
        for s in got.snapshots { expect(gate.accept(s), "seq increases") }
        got = read(client, seconds: 0.75)
        expect(got.snapshots.count >= 2 && got.snapshots.allSatisfy { $0.state.mode == .operating }, "heartbeat while operating: \(got.snapshots.count)")
        for s in got.snapshots { expect(gate.accept(s), "heartbeat seq increases") }
        expect(zip(got.snapshots, got.snapshots.dropFirst()).allSatisfy { $0.issuedMs <= $1.issuedMs }, "issuedMs monotonic")

        // Geometry-only bursts are coalesced to at most ~10 Hz; the final geometry is delivered.
        let burstStart = Date()
        for i in 1...60 {
            pub.mutate { r, _ in r.update(t(1)) { $0.avoid = [CompanionRect(x: Double(i), y: 0, width: 100, height: 100)] } }
            usleep(5_000)
        }
        let burstSeconds = Date().timeIntervalSince(burstStart)
        got = read(client, seconds: 1) { $0.snapshots.last?.state.avoid.first?.x == 60 }
        let geometryFrames = got.snapshots.filter { $0.state.avoid.first?.x != 0 }.count
        expect(got.snapshots.last?.state.avoid.first?.x == 60, "latest geometry delivered")
        expect(Double(geometryFrames) <= burstSeconds * 10 + 4, "geometry coalesced: \(geometryFrames) frames in \(burstSeconds)s")
        for s in got.snapshots { expect(gate.accept(s), "seq increases") }

        // Outcome pulse, then steady idle with ttl 0 and no heartbeat.
        pub.mutate { r, now in r.exit(t(1), outcome: .completed, nowMs: now) }
        got = read(client, seconds: 2.5) { $0.snapshots.contains { $0.state == .idle } }
        expect(got.snapshots.contains { $0.state == CompanionActivityState(outcome: .completed) }, "completed pulse")
        expect(got.snapshots.last?.state == .idle && got.snapshots.last?.ttlMs == 0, "pulse resets to idle")
        got = read(client, seconds: 0.5)
        expect(got.snapshots.isEmpty, "no heartbeat while idle")

        // Backpressure: a subscriber that stops reading never blocks callers, keeps only the latest frame, and is
        // dropped once a started frame stalls past the timeout.
        let (slowServer, slowClient) = pair()
        var small: Int32 = 2048
        setsockopt(slowServer, SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(slowClient, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        pub.attach(slowServer)
        expect(wait(2) { pub.subscriberCount == 2 }, "second subscriber")
        let startCall = Date()
        for i in 0..<3000 {
            pub.mutate { r, _ in r.queued = i % 2 == 0 } // every call is an immediate transition
        }
        let enqueueSeconds = Date().timeIntervalSince(startCall)
        expect(enqueueSeconds < 0.5, "enqueueing 3000 changes never blocks: \(enqueueSeconds)s")
        pub.drain()
        got = read(client, seconds: 2) { $0.snapshots.last?.state.queued == false && $0.snapshots.count > 10 }
        for s in got.snapshots { expect(gate.accept(s), "fast subscriber seq increases") }
        expect(got.snapshots.last?.state.queued == false, "fast subscriber sees latest")
        expect(wait(3) { pub.subscriberCount == 1 }, "stalled subscriber dropped")
        let slow = read(slowClient, seconds: 2) { $0.eof }
        var slowGate = CompanionSequenceGate()
        expect(slow.eof && slow.snapshots.allSatisfy { slowGate.accept($0) }, "stalled subscriber got whole frames then EOF")
        close(slowClient)

        // A subscriber that writes anything is disconnected (one-way protocol).
        let (talkServer, talkClient) = pair()
        pub.attach(talkServer)
        expect(wait(2) { pub.subscriberCount == 2 }, "talker attached")
        _ = read(talkClient, seconds: 1) { !$0.snapshots.isEmpty }
        var byte: UInt8 = 0x7b
        expect(send(talkClient, &byte, 1, 0) == 1, "subscriber writes")
        expect(wait(2) { pub.subscriberCount == 1 }, "writer dropped")
        expect(read(talkClient, seconds: 2) { $0.eof }.eof, "writer sees EOF")
        close(talkClient)

        // A disconnected subscriber is dropped without SIGPIPE (this process does not ignore SIGPIPE).
        close(client)
        for i in 0..<20 { pub.mutate { r, _ in r.queued = i % 2 == 0 } }
        expect(wait(2) { pub.subscriberCount == 0 }, "disconnected subscriber dropped")

        // Subscriber limit.
        let limited = CompanionPublisher(config(pacepup))
        var clients: [Int32] = []
        for _ in 0..<6 { let (s, c) = pair(); limited.attach(s); clients.append(c) }
        expect(wait(2) { limited.subscriberCount == 4 }, "at most four subscribers")
        limited.stop()
        expect(clients.allSatisfy { read($0, seconds: 2) { $0.eof }.eof }, "stop closes every subscriber")
        clients.forEach { close($0) }
        pub.stop(); pub.stop()
        expect(pub.subscriberCount == 0, "stop idempotent")
    }

    static func listener() {
        let base = NSTemporaryDirectory()
        var template = Array((base.hasSuffix("/") ? base : base + "/").utf8CString.dropLast()) + Array("mcc.XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { fatalError("mkdtemp") }
        let root = String(cString: made)
        defer { _ = try? FileManager.default.removeItem(atPath: root) }
        let dir = root + "/s", path = dir + "/companion-v1.sock"
        expect(mkdir(dir, 0o755) == 0, "parent created 0755")
        var c = config(pacepup)
        c.socketURL = URL(fileURLWithPath: path)
        let pub = CompanionPublisher(c)
        do { try pub.start() } catch { expect(false, "start: \(error)") }
        var info = stat()
        expect(lstat(dir, &info) == 0 && info.st_mode & 0o777 == 0o700 && info.st_uid == geteuid(), "parent tightened to 0700")
        expect(lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_mode & 0o777 == 0o600, "socket 0600")

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        expect(connected == 0, "client connects")
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let got = read(fd, seconds: 2) { !$0.snapshots.isEmpty }
        expect(got.snapshots.first?.state == .idle, "listener pushes current snapshot")
        pub.stop()
        expect(read(fd, seconds: 2) { $0.eof }.eof, "stop closes subscriber")
        close(fd)
        expect(lstat(path, &info) != 0, "socket unlinked on stop")

        // Unexpected files and symlinks are never replaced or followed.
        expect(FileManager.default.createFile(atPath: path, contents: Data("x".utf8)), "regular file planted")
        expectThrows("regular file at socket path") { try CompanionPublisher(c).start() }
        expect(FileManager.default.fileExists(atPath: path), "planted file kept")
        let link = root + "/link"
        expect(symlink(dir, link) == 0, "symlink parent")
        var linked = c; linked.socketURL = URL(fileURLWithPath: link + "/companion-v1.sock")
        expectThrows("symlinked parent") { try CompanionPublisher(linked).start() }
    }

    /// The bridge API accepts no strings, so no caller can route copy, names or identifiers onto the wire.
    static func sourceScan(_ src: String) {
        guard let text = try? String(contentsOfFile: src + "/CompanionPublisher.swift", encoding: .utf8),
              let bridge = text.range(of: "final class CompanionBridge") else { return expect(false, "read CompanionPublisher.swift") }
        let funcs = text[bridge.lowerBound...].split(separator: "\n").filter { $0.contains("func ") }
        expect(funcs.count >= 8, "bridge functions found")
        for line in funcs { expect(!line.contains("String"), "bridge API has no String: \(line)") }
        let proto = (try? String(contentsOfFile: src + "/CompanionProtocol.swift", encoding: .utf8)) ?? ""
        expect(!proto.contains("import AppKit") && !proto.contains("NSWorkspace"), "protocol stays headless")
    }
}
