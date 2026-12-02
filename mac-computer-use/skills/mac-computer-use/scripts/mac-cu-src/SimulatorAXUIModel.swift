import Foundation
import CoreFoundation

/// Closed wire types shared by LCD, inspection service, and command routing. No selector or expression input.
enum SimulatorAXWireError: Error { case invalidEnvelope }
typealias SimulatorAXValue = SimulatorAXScalar
private func requireWire(_ ok: Bool) throws { if !ok { throw SimulatorAXWireError.invalidEnvelope } }

enum SimulatorAXScalar: Equatable {
    case string(String), number(Double), boolean(Bool)
    init?(_ object: Any?) {
        if let n = object as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .boolean(n.boolValue) }
            else if n.doubleValue.isFinite { self = .number(n.doubleValue) } else { return nil }
        } else if let s = object as? String, s.utf16.count <= 65536 { self = .string(s) } else { return nil }
    }
    init(_ wire: [String: Any]) throws {
        guard Set(wire.keys) == ["type", "value"], let type = wire["type"] as? String,
              let parsed = Self(wire["value"]), parsed.kind == type else { throw SimulatorAXWireError.invalidEnvelope }
        if case .number = parsed, let n = wire["value"] as? NSNumber {
            let enc = String(cString: n.objCType)
            try requireWire((!"csilq".contains(enc) || Double(exactly: n.int64Value) != nil)
                && (!"CSILQ".contains(enc) || Double(exactly: n.uint64Value) != nil))
        }
        self = parsed
    }
    var object: Any { switch self { case .string(let s): s; case .number(let n): n; case .boolean(let b): b } }
    var kind: String { switch self { case .string: "string"; case .number: "number"; case .boolean: "boolean" } }
    var wire: [String: Any] { ["type": kind, "value": object] }
    var dictionary: [String: Any] { wire }
    var isValid: Bool { Self(object) == self }
    var text: String { switch self { case .string(let s): s; case .number(let n): String(n); case .boolean(let b): b ? "true" : "false" } }
    func draft(_ text: String) throws -> Self {
        switch self {
        case .string: try requireWire(text.utf16.count <= 65536); return .string(text)
        case .number:
            guard let n = Double(text), n.isFinite, !text.isEmpty, text == text.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw SimulatorAXWireError.invalidEnvelope
            }
            return .number(n)
        case .boolean: try requireWire(text == "true" || text == "false"); return .boolean(text == "true")
        }
    }
}

struct SimulatorAXEnvelope {
    let captureID, nodeID, operation: String, expected, value: SimulatorAXScalar?, handle: String?
    init(_ wire: [String: Any]) throws {
        func req(_ k: String) throws -> String { guard let s = wire[k] as? String, !s.isEmpty else { throw SimulatorAXWireError.invalidEnvelope }; return s }
        captureID = try req("captureID"); nodeID = try req("nodeID"); operation = try req("operation")
        var extra: [String] = [], old: SimulatorAXScalar?, new: SimulatorAXScalar?, tok: String?
        switch operation {
        case "press", "increment", "decrement": break
        case "custom", "restore": extra = ["handle"]; tok = try req("handle")
        case "setValue":
            guard let e = wire["expected"] as? [String: Any], let v = wire["value"] as? [String: Any] else { throw SimulatorAXWireError.invalidEnvelope }
            old = try SimulatorAXScalar(e); new = try SimulatorAXScalar(v); try requireWire(old?.kind == new?.kind); extra = ["expected", "value"]
        default: throw SimulatorAXWireError.invalidEnvelope
        }
        try requireWire(Set(wire.keys) == Set(["captureID", "nodeID", "operation"] + extra))
        (expected, value, handle) = (old, new, tok)
    }
}

struct SimulatorAXUIField {
    let status, text: String
    init(_ wire: [String: Any]) throws {
        guard let s = wire["status"] as? String, ["available", "nil", "unsupported", "failed", "redacted"].contains(s) else { throw SimulatorAXWireError.invalidEnvelope }
        status = s; text = s == "available" ? wire["value"].map { String(describing: $0) } ?? "" : wire["diagnostic"] as? String ?? ""
    }
}

struct SimulatorAXUINode {
    let id: String, parent: String?, children: [String], fields: [String: SimulatorAXUIField], value: SimulatorAXScalar?
    let custom: [(handle: String, name: SimulatorAXUIField)], operations: Set<String>, reasons: [String]
    init(_ row: [String: Any]) throws {
        guard let id = row["nodeID"] as? String, !id.isEmpty, let children = row["childIDs"] as? [String],
              let fields = row["fields"] as? [String: [String: Any]] else { throw SimulatorAXWireError.invalidEnvelope }
        self.id = id; parent = row["parentID"] as? String; self.children = children
        self.fields = try fields.mapValues(SimulatorAXUIField.init)
        value = try (row["typedValue"] as? [String: Any]).map(SimulatorAXScalar.init)
        custom = try (row["customActions"] as? [[String: Any]] ?? []).map {
            guard let h = $0["handle"] as? String, let n = $0["name"] as? [String: Any] else { throw SimulatorAXWireError.invalidEnvelope }
            return (h, try SimulatorAXUIField(n))
        }
        let caps = row["capabilities"] as? [String: Any] ?? [:]
        operations = Set(caps["operations"] as? [String] ?? []); reasons = caps["reasons"] as? [String] ?? ["Guest action qualification unavailable"]
    }
}

struct SimulatorAXUISnapshot {
    let captureID: String, nodes: [String: SimulatorAXUINode], summary: String, expiresMonotonicNS: UInt64?
    init(_ wire: [String: Any]) throws {
        guard let id = wire["captureID"] as? String, !id.isEmpty, let rows = wire["nodes"] as? [[String: Any]],
              let target = wire["target"] as? [String: Any], let scope = wire["scope"] as? [String: Any] else { throw SimulatorAXWireError.invalidEnvelope }
        var map: [String: SimulatorAXUINode] = [:]
        for row in rows { let n = try SimulatorAXUINode(row); try requireWire(map.updateValue(n, forKey: n.id) == nil) }
        for n in map.values {
            try requireWire((n.parent.map { map[$0] != nil } ?? true) && Set(n.children).count == n.children.count && n.children.allSatisfy { map[$0]?.parent == n.id })
        }
        captureID = id; nodes = map; expiresMonotonicNS = (wire["expiresMonotonicNS"] as? NSNumber)?.uint64Value
        summary = "Capture: \(id)\nTarget: \(target)\nScope: \(scope)\nQualification: \(wire["qualificationFingerprint"] ?? [:])\nRead: \(wire["startedMonotonicNS"] ?? "?")…\(wire["finishedMonotonicNS"] ?? "?") ns\n\(wire["identityQualification"] ?? "")\n\(wire["truncations"] ?? [])"
    }
}

/// Rich snapshot additions must not alter the legacy tap equality contract.
func simulatorAXLegacyRow(_ row: [String: Any]) -> [String: Any] {
    let extra: Set<String> = ["captureID", "nodeID", "parentID", "childIDs", "sourceFrame", "fields", "customActionHandles", "customActions", "typedValue", "capabilities"]
    return row.filter { !extra.contains($0.key) }
}
