// Companion Protocol v1 (docs/design/companion-protocol-v1.md): the typed, privacy-projected activity state that mac-cu
// publishes one way to an authenticated desktop companion. Pure Foundation, CoreGraphics and the Darwin timebase, with
// no AppKit, so every rule here runs headlessly in tests/companion-selfcheck.swift.
//
// Privacy boundary: no type in this file stores a String supplied by a caller. The wire carries only the enum raw values
// below, the per-launch epoch UUID, counters, clocks and rectangles. Protected and approval states carry no geometry.
import CoreGraphics
import Darwin
import Foundation

// MARK: - Vocabulary

enum CompanionMode: String, CaseIterable {
    case idle, queued, observing, operating, foreground, tutor, approval, protected

    /// approval/protected > foreground > operating > tutor > observing > queued > idle; protected wins a tie with approval.
    var priority: Int {
        switch self {
        case .idle: 0
        case .queued: 1
        case .observing: 2
        case .tutor: 3
        case .operating: 4
        case .foreground: 5
        case .approval: 6
        case .protected: 7
        }
    }
    /// Modes that never carry geometry, step counts, risk or queue state.
    var isSealed: Bool { self == .approval || self == .protected }
    /// Only these modes publish avoid rectangles; idle, queued and observing never do.
    var carriesGeometry: Bool { self == .foreground || self == .operating || self == .tutor }
}

enum CompanionRisk: String, CaseIterable { case none, caution }

enum CompanionOutcome: String, CaseIterable {
    case none, completed, failed, takeover, killswitch

    /// A later outcome replaces an active pulse only when it is at least as significant.
    var rank: Int {
        switch self {
        case .none: 0
        case .completed: 1
        case .failed: 2
        case .takeover: 3
        case .killswitch: 4
        }
    }
}

enum CompanionTutorTone: String, CaseIterable { case active, verified, protected, warning }

enum CompanionTutorResolution: String, CaseIterable {
    case focused, windowOnly = "window_only", offscreen, windowHidden = "window_hidden", targetNotFound = "target_not_found"
}

/// Tutor progress without any copy: `current` is the 1-based step number, `1...total`.
struct CompanionTutorSummary: Equatable {
    var tone: CompanionTutorTone
    var stepVerified: Bool
    var completed: Bool
    var resolution: CompanionTutorResolution
    var current: Int
    var total: Int

    var isValid: Bool { total >= 1 && total <= CompanionWire.maxTutorSteps && current >= 1 && current <= total }
}

/// A rectangle in global AX/Quartz top-left logical points (`space: cg-global-pt-v1`).
struct CompanionRect: Equatable, Hashable {
    var x: Double, y: Double, width: Double, height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    /// Snaps outward to whole points so the encoding is stable and still covers the source. Nil for empty, non-finite or
    /// absurd rectangles.
    init?(covering r: CGRect) {
        let values = [r.minX, r.minY, r.maxX, r.maxY].map(Double.init)
        guard values.allSatisfy({ $0.isFinite && abs($0) <= CompanionWire.maxCoordinate }) else { return nil }
        let minX = values[0].rounded(.down), minY = values[1].rounded(.down)
        let maxX = values[2].rounded(.up), maxY = values[3].rounded(.up)
        self.init(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard isValid else { return nil }
    }
    var isValid: Bool {
        [x, y, width, height].allSatisfy { $0.isFinite && abs($0) <= CompanionWire.maxCoordinate } && width > 0 && height > 0
    }
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

enum CompanionWire {
    static let version = 1
    static let space = "cg-global-pt-v1"
    static let maxPayloadBytes = 4096
    static let maxAvoidRects = 8
    static let maxTutorSteps = 20
    static let maxCoordinate = 1_000_000.0
    static let activeTTLMs: UInt64 = 3000
    static let outcomePulseMs: UInt64 = 1500
    static let protectedPulseMs: UInt64 = 1500
    static let keys: Set<String> = ["v", "epoch", "seq", "issuedMs", "ttlMs", "mode", "risk", "queued", "outcome", "tutor",
                                    "space", "primaryHeight", "avoid"]
    static let tutorKeys: Set<String> = ["tone", "stepVerified", "completed", "resolution", "current", "total"]
}

enum CompanionProtocolError: Error, Equatable {
    case invalidLength(Int)
    case invalidJSON
    case unknownKey(String)
    case missingKey(String)
    case invalidValue(String)
    case privacyViolation(String)
}

// MARK: - Clock

/// Host monotonic continuous milliseconds (`mach_continuous_time`, which keeps counting across sleep).
func companionMonotonicMs() -> UInt64 {
    var base = mach_timebase_info_data_t()
    mach_timebase_info(&base)
    let ticks = mach_continuous_time()
    guard base.denom != 0 else { return ticks / 1_000_000 }
    let (high, low) = ticks.multipliedFullWidth(by: UInt64(base.numer))
    let nanos = UInt64(base.denom).dividingFullWidth((high, low)).quotient
    return nanos / 1_000_000
}

// MARK: - Activity state and privacy projection

/// The published activity before the header (epoch, seq, clocks) is attached. `projected` enforces the privacy rules.
struct CompanionActivityState: Equatable {
    var mode: CompanionMode = .idle
    var risk: CompanionRisk = .none
    var queued = false
    var outcome: CompanionOutcome = .none
    var tutor: CompanionTutorSummary?
    var primaryHeight: Double = 0
    var avoid: [CompanionRect] = []

    static let idle = CompanionActivityState()

    var ttlMs: UInt64 { mode != .idle || outcome != .none ? CompanionWire.activeTTLMs : 0 }

    /// Hard privacy projection: sealed modes (and a Tutor on a protected surface) drop every geometry, count and flag;
    /// the tutor object exists only in tutor mode; invalid rectangles are dropped; primaryHeight is 0 without geometry.
    var projected: CompanionActivityState {
        var s = self
        if s.mode == .tutor {
            if s.tutor?.tone == .protected { s.mode = .protected } else if s.tutor?.isValid != true { s.mode = .idle }
        }
        if s.mode != .tutor { s.tutor = nil }
        if s.mode.isSealed {
            s.risk = .none; s.queued = false; s.tutor = nil; s.primaryHeight = 0; s.avoid = []
            return s
        }
        if !s.mode.carriesGeometry { s.avoid = [] }
        var seen = Set<CompanionRect>()
        s.avoid = Array(s.avoid.filter { $0.isValid && seen.insert($0).inserted }.prefix(CompanionWire.maxAvoidRects))
        if !(s.primaryHeight.isFinite && s.primaryHeight > 0 && s.primaryHeight <= CompanionWire.maxCoordinate) { s.avoid = [] }
        if s.avoid.isEmpty { s.primaryHeight = 0 }
        return s
    }

    /// Same publication apart from geometry (coalesced at 10 Hz); any other difference is published immediately.
    func differsOnlyInGeometry(from other: CompanionActivityState) -> Bool {
        var a = self, b = other
        (a.avoid, a.primaryHeight, b.avoid, b.primaryHeight) = ([], 0, [], 0)
        return a == b && self != other
    }
}

// MARK: - Scoped activities

/// Identifies one scoped activity. Zero is the inert token handed out while no publisher runs.
struct CompanionScopeToken: Hashable {
    let rawValue: UInt64
    static let inert = CompanionScopeToken(rawValue: 0)
}

struct CompanionScope: Equatable {
    var mode: CompanionMode
    var risk: CompanionRisk = .none
    var avoid: [CompanionRect] = []
    var primaryHeight: Double = 0
    var tutor: CompanionTutorSummary?
    /// Tutor on an OS security/settings/approval surface: always projected as `protected`, never with geometry or counts.
    var protectedSurface = false
    /// Monotonic ms after which a pulse scope (protected refusal) ends by itself.
    var expiresMs: UInt64?

    /// The mode this scope competes with: a protected-surface or protected-tone tutor counts as `protected`.
    var effectiveMode: CompanionMode {
        guard mode == .tutor else { return mode }
        if protectedSurface || tutor?.tone == .protected { return .protected }
        return tutor?.isValid == true ? .tutor : .idle
    }
}

/// Pure priority reduction across concurrent scoped activities. Each scope enters, updates and exits by its own token,
/// so an earlier operation that finishes late never clears a newer one; equal priorities go to the newest token.
struct CompanionActivityReducer {
    private(set) var scopes: [UInt64: CompanionScope] = [:]
    var queued = false
    private(set) var outcome: CompanionOutcome = .none
    private(set) var outcomeUntilMs: UInt64 = 0

    mutating func enter(_ token: CompanionScopeToken, _ scope: CompanionScope) {
        guard token != .inert else { return }
        scopes[token.rawValue] = scope
    }

    @discardableResult
    mutating func update(_ token: CompanionScopeToken, _ change: (inout CompanionScope) -> Void) -> Bool {
        guard token != .inert, var scope = scopes[token.rawValue] else { return false }
        change(&scope); scopes[token.rawValue] = scope; return true
    }

    /// Ends one scope. The outcome pulses only when this call actually removed the scope.
    @discardableResult
    mutating func exit(_ token: CompanionScopeToken, outcome: CompanionOutcome = .none, nowMs: UInt64) -> Bool {
        guard token != .inert, scopes.removeValue(forKey: token.rawValue) != nil else { return false }
        pulse(outcome, nowMs: nowMs)
        return true
    }

    mutating func pulse(_ new: CompanionOutcome, nowMs: UInt64) {
        guard new != .none else { return }
        let active = nowMs < outcomeUntilMs ? outcome : .none
        guard new.rank >= active.rank else { return }
        outcome = new; outcomeUntilMs = nowMs + CompanionWire.outcomePulseMs
    }

    /// Drops expired pulse scopes and an expired outcome.
    mutating func prune(nowMs: UInt64) {
        scopes = scopes.filter { $0.value.expiresMs.map { $0 > nowMs } ?? true }
        if nowMs >= outcomeUntilMs { outcome = .none }
    }

    /// The earliest future moment the reduced state changes by time alone.
    func nextDeadline(nowMs: UInt64) -> UInt64? {
        let times = scopes.values.compactMap(\.expiresMs) + (outcome != .none ? [outcomeUntilMs] : [])
        return times.filter { $0 > nowMs }.min()
    }

    func state(nowMs: UInt64) -> CompanionActivityState {
        let live = scopes.filter { $0.value.expiresMs.map { $0 > nowMs } ?? true }
            .sorted { $0.key > $1.key } // newest first
        var s = CompanionActivityState()
        s.queued = queued
        s.outcome = nowMs < outcomeUntilMs ? outcome : .none
        let winner = live.max { a, b in
            let pa = a.value.effectiveMode.priority, pb = b.value.effectiveMode.priority
            return pa != pb ? pa < pb : a.key < b.key
        }
        guard let (_, top) = winner, top.effectiveMode != .idle else {
            s.mode = queued ? .queued : .idle
            return s.projected
        }
        s.mode = top.effectiveMode
        if s.mode.isSealed { return s.projected }
        if s.mode == .tutor { s.tutor = top.tutor }
        s.risk = live.contains { $0.value.risk == .caution && !$0.value.effectiveMode.isSealed } ? .caution : .none
        // Geometry: the winner's rectangles first, then other live non-sealed scopes', deduplicated and capped.
        let geometric = [top] + live.map(\.value).filter { $0 != top && !$0.effectiveMode.isSealed && $0.effectiveMode != .idle }
        s.avoid = geometric.flatMap(\.avoid)
        s.primaryHeight = geometric.first { !$0.avoid.isEmpty && $0.primaryHeight > 0 }?.primaryHeight ?? 0
        return s.projected
    }
}

// MARK: - Snapshot (wire object)

struct CompanionSnapshot: Equatable {
    var epoch: String
    var seq: UInt64
    var issuedMs: UInt64
    var state: CompanionActivityState

    /// Attaches the header to the projected state.
    init(state: CompanionActivityState, epoch: String, seq: UInt64, issuedMs: UInt64) {
        self.epoch = epoch.uppercased(); self.seq = seq; self.issuedMs = issuedMs; self.state = state.projected
    }

    var ttlMs: UInt64 { state.ttlMs }

    /// Canonical encoding: sorted keys, no whitespace, whole numbers without a fraction. Fails closed on any invariant.
    func encoded() throws -> Data {
        let s = state.projected
        guard s == state else { throw CompanionProtocolError.privacyViolation("state is not projected") }
        guard UUID(uuidString: epoch) != nil else { throw CompanionProtocolError.invalidValue("epoch") }
        guard seq >= 1 else { throw CompanionProtocolError.invalidValue("seq") }
        var parts: [String] = []
        parts.append("\"avoid\":[" + s.avoid.map { r in "[" + [r.x, r.y, r.width, r.height].map(Self.number).joined(separator: ",") + "]" }
            .joined(separator: ",") + "]")
        parts.append("\"epoch\":\"\(epoch)\"")
        parts.append("\"issuedMs\":\(issuedMs)")
        parts.append("\"mode\":\"\(s.mode.rawValue)\"")
        parts.append("\"outcome\":\"\(s.outcome.rawValue)\"")
        parts.append("\"primaryHeight\":\(Self.number(s.primaryHeight))")
        parts.append("\"queued\":\(s.queued)")
        parts.append("\"risk\":\"\(s.risk.rawValue)\"")
        parts.append("\"seq\":\(seq)")
        parts.append("\"space\":\"\(CompanionWire.space)\"")
        parts.append("\"ttlMs\":\(s.ttlMs)")
        if let t = s.tutor {
            parts.append("\"tutor\":{\"completed\":\(t.completed),\"current\":\(t.current),\"resolution\":\"\(t.resolution.rawValue)\","
                + "\"stepVerified\":\(t.stepVerified),\"tone\":\"\(t.tone.rawValue)\",\"total\":\(t.total)}")
        }
        parts.append("\"v\":\(CompanionWire.version)")
        let data = Data(("{" + parts.joined(separator: ",") + "}").utf8)
        guard (1...CompanionWire.maxPayloadBytes).contains(data.count) else { throw CompanionProtocolError.invalidLength(data.count) }
        return data
    }

    /// Whole numbers print without a fraction; others use Swift's shortest round-trip form (valid JSON).
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 9_007_199_254_740_992 { return String(Int64(value)) }
        return "\(value)"
    }

    /// Strict decoding: exactly the v1 keys, exact types, valid enums, rectangles and the privacy invariants.
    static func decode(_ data: Data) throws -> CompanionSnapshot {
        guard (1...CompanionWire.maxPayloadBytes).contains(data.count) else { throw CompanionProtocolError.invalidLength(data.count) }
        guard let object = try? JSONSerialization.jsonObject(with: data), let o = object as? [String: Any] else {
            throw CompanionProtocolError.invalidJSON
        }
        if let extra = Set(o.keys).subtracting(CompanionWire.keys).sorted().first { throw CompanionProtocolError.unknownKey(extra) }
        for key in CompanionWire.keys.subtracting(["tutor"]).sorted() where o[key] == nil { throw CompanionProtocolError.missingKey(key) }

        guard try integer(o["v"], "v") == 1 else { throw CompanionProtocolError.invalidValue("v") }
        guard let epoch = o["epoch"] as? String, UUID(uuidString: epoch) != nil else { throw CompanionProtocolError.invalidValue("epoch") }
        let seq = try integer(o["seq"], "seq"), issued = try integer(o["issuedMs"], "issuedMs"), ttl = try integer(o["ttlMs"], "ttlMs")
        guard seq >= 1 else { throw CompanionProtocolError.invalidValue("seq") }
        var s = CompanionActivityState()
        s.mode = try enumValue(o["mode"], "mode")
        s.risk = try enumValue(o["risk"], "risk")
        s.outcome = try enumValue(o["outcome"], "outcome")
        s.queued = try bool(o["queued"], "queued")
        guard o["space"] as? String == CompanionWire.space else { throw CompanionProtocolError.invalidValue("space") }
        s.primaryHeight = try double(o["primaryHeight"], "primaryHeight")
        guard let rawAvoid = o["avoid"] as? [Any], rawAvoid.count <= CompanionWire.maxAvoidRects else {
            throw CompanionProtocolError.invalidValue("avoid")
        }
        s.avoid = try rawAvoid.map { item in
            guard let a = item as? [Any], a.count == 4 else { throw CompanionProtocolError.invalidValue("avoid") }
            let v = try a.map { try double($0, "avoid") }
            let r = CompanionRect(x: v[0], y: v[1], width: v[2], height: v[3])
            guard r.isValid else { throw CompanionProtocolError.invalidValue("avoid") }
            return r
        }
        if let rawTutor = o["tutor"] {
            guard s.mode == .tutor else { throw CompanionProtocolError.privacyViolation("tutor outside tutor mode") }
            guard let t = rawTutor as? [String: Any] else { throw CompanionProtocolError.invalidValue("tutor") }
            if let extra = Set(t.keys).subtracting(CompanionWire.tutorKeys).sorted().first { throw CompanionProtocolError.unknownKey("tutor." + extra) }
            for key in CompanionWire.tutorKeys.sorted() where t[key] == nil { throw CompanionProtocolError.missingKey("tutor." + key) }
            let summary = CompanionTutorSummary(
                tone: try enumValue(t["tone"], "tutor.tone"), stepVerified: try bool(t["stepVerified"], "tutor.stepVerified"),
                completed: try bool(t["completed"], "tutor.completed"), resolution: try enumValue(t["resolution"], "tutor.resolution"),
                current: Int(try integer(t["current"], "tutor.current")), total: Int(try integer(t["total"], "tutor.total")))
            guard summary.isValid else { throw CompanionProtocolError.invalidValue("tutor") }
            guard summary.tone != .protected else { throw CompanionProtocolError.privacyViolation("protected tutor must be mode protected") }
            s.tutor = summary
        } else if s.mode == .tutor {
            throw CompanionProtocolError.missingKey("tutor")
        }
        if s.mode.isSealed, s.risk != .none || s.queued || !s.avoid.isEmpty || s.primaryHeight != 0 {
            throw CompanionProtocolError.privacyViolation("\(s.mode.rawValue) carries state")
        }
        guard s.avoid.isEmpty ? s.primaryHeight == 0 : (s.primaryHeight > 0 && s.primaryHeight <= CompanionWire.maxCoordinate) else {
            throw CompanionProtocolError.invalidValue("primaryHeight")
        }
        guard ttl == s.ttlMs else { throw CompanionProtocolError.invalidValue("ttlMs") }
        guard s.projected == s else { throw CompanionProtocolError.privacyViolation("state is not projected") }
        return CompanionSnapshot(state: s, epoch: epoch, seq: seq, issuedMs: issued)
    }

    private static func isBoolean(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }
    private static func integer(_ raw: Any?, _ key: String) throws -> UInt64 {
        guard let n = raw as? NSNumber, !isBoolean(n), n.doubleValue >= 0, n.doubleValue == n.doubleValue.rounded(),
              n.doubleValue < 9_007_199_254_740_992 else { throw CompanionProtocolError.invalidValue(key) }
        return n.uint64Value
    }
    private static func double(_ raw: Any?, _ key: String) throws -> Double {
        guard let n = raw as? NSNumber, !isBoolean(n), n.doubleValue.isFinite else { throw CompanionProtocolError.invalidValue(key) }
        return n.doubleValue
    }
    private static func bool(_ raw: Any?, _ key: String) throws -> Bool {
        guard let n = raw as? NSNumber, isBoolean(n) else { throw CompanionProtocolError.invalidValue(key) }
        return n.boolValue
    }
    private static func enumValue<E: RawRepresentable>(_ raw: Any?, _ key: String) throws -> E where E.RawValue == String {
        guard let text = raw as? String, let value = E(rawValue: text) else { throw CompanionProtocolError.invalidValue(key) }
        return value
    }
}

// MARK: - Framing and sequencing

/// 4-byte unsigned big-endian payload length (1...4096) followed by the UTF-8 JSON object.
enum CompanionFraming {
    static func frame(_ payload: Data) throws -> Data {
        guard (1...CompanionWire.maxPayloadBytes).contains(payload.count) else { throw CompanionProtocolError.invalidLength(payload.count) }
        var length = UInt32(payload.count).bigEndian
        var out = withUnsafeBytes(of: &length) { Data($0) }
        out.append(payload)
        return out
    }
}

/// Incremental reader for a subscriber: returns complete payloads and fails closed on an invalid length.
struct CompanionFrameDecoder {
    private var buffer = Data()

    mutating func append(_ bytes: Data) throws -> [Data] {
        buffer.append(bytes)
        var payloads: [Data] = []
        while buffer.count >= 4 {
            let header = [UInt8](buffer.prefix(4))
            let length = Int(UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8 | UInt32(header[3]))
            guard (1...CompanionWire.maxPayloadBytes).contains(length) else { throw CompanionProtocolError.invalidLength(length) }
            guard buffer.count >= 4 + length else { break }
            payloads.append(Data(buffer.dropFirst(4).prefix(length)))
            buffer = Data(buffer.dropFirst(4 + length))
        }
        return payloads
    }
}

/// Subscriber-side ordering: a new epoch restarts the sequence; within an epoch `seq` must strictly increase.
struct CompanionSequenceGate {
    private(set) var epoch: String?
    private(set) var lastSeq: UInt64 = 0

    mutating func accept(_ s: CompanionSnapshot) -> Bool {
        if s.epoch != epoch { epoch = s.epoch; lastSeq = s.seq; return true }
        guard s.seq > lastSeq else { return false }
        lastSeq = s.seq; return true
    }
}
