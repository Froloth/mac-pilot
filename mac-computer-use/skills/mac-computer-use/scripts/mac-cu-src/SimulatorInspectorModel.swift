import Foundation
import CoreFoundation
import simd

private extension NSNumber {
    var isBool: Bool { CFGetTypeID(self) == CFBooleanGetTypeID() }
    var isFloat: Bool { ["f", "d"].contains(String(cString: objCType)) }
}
private extension Dictionary where Key == String, Value == Any {
    func val<T>(_ k: String) -> T? { self[k] as? T }
    func isOptStr(_ k: String) -> Bool { self[k] is String || self[k] is NSNull }
}
private func require(_ ok: Bool, _ reason: String) throws { if !ok { throw InspectorFailure.invalid(reason) } }

// Immutable capture values. Raw dictionaries are consumed only at this boundary.
indirect enum InspectorValue: Equatable {
    case null, bool(Bool), number(Double), integer(String), string(String), array([InspectorValue]), object([String: InspectorValue])
    init(_ raw: Any) throws {
        switch raw {
        case is NSNull: self = .null
        case let n as NSNumber where n.isBool: self = .bool(n.boolValue)
        case let n as NSNumber where !n.isFloat: self = .integer(n.stringValue)
        case let n as NSNumber: try require(n.doubleValue.isFinite, "Nonfinite property"); self = .number(n.doubleValue)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(try a.map(Self.init))
        case let d as [String: Any]: self = .object(try d.mapValues(Self.init))
        default: throw InspectorFailure.invalid("Invalid property type")
        }
    }
    var text: String { displayText(limit: .max) }
    func displayText(limit: Int = 2000) -> String {
        var out = "", rem = max(0, limit)
        func put(_ s: String) { let p = s.prefix(rem); out += p; rem -= p.count }
        func visit(_ v: InspectorValue) {
            guard rem > 0 else { return }
            switch v {
            case .null: put("Unavailable")
            case .bool(let b): put("\(b)")
            case .number(let n): put("\(n)")
            case .integer(let s), .string(let s): put(s)
            case .array(let a):
                for (i, x) in a.enumerated() where rem > 0 { if i > 0 { put(", ") }; visit(x) }
            case .object(let d):
                for (i, k) in d.keys.sorted().enumerated() where rem > 0 { if i > 0 { put("; ") }; put("\(k): "); visit(d[k]!) }
            }
        }
        visit(self); return rem == 0 ? out + "…" : out
    }
}

// SwiftUI IDs have no membership in the UIKit registry or geometry map.
enum InspectorNodeKind { case uiKit, swiftUI }
struct InspectorSwiftUIProperty { let id: UInt32; let attribute, original: InspectorValue }
struct InspectorSwiftUINode {
    let id, parentID, hostingNodeID: String, childOrdinal, depth: Int, properties: [InspectorSwiftUIProperty]; var children: [String]
    var typeName: String {
        for p in properties where p.id == 0 {
            if case .object(let a) = p.attribute,
               let t = ["type", "readableType"].compactMap({ if case .string(let s) = a[$0] { s } else { nil } }).first { return t }
        }
        return "타입 정보 없음"
    }
}
struct InspectorSwiftUIHost {
    let hostingNodeID, sceneID, status: String, reason: String?, graphStatus, rendering: InspectorValue, roots: [String], compositeAssetID: String?
    private static let labels = ["available": "선언형 계층 수집됨", "empty": "기록된 계층 없음 · 실행 중인 앱의 SwiftUI 기록 준비 필요",
                                 "overbudget": "계층 한도 초과", "error": "계층 수집 실패"]
    var message: String {
        "SwiftUI: \(Self.labels[status] ?? "계층 사용 불가 · 앱의 SwiftUI 기록 준비 상태 확인 필요")" + (reason.map { " · \($0.prefix(1000))" } ?? "")
    }
}
struct InspectorSwiftUIGraph {
    let scope, processLifetime: InspectorValue, nodes: [String: InspectorSwiftUINode], hosts: [String: InspectorSwiftUIHost], order: [String]
    static func integer(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, !n.isBool, !n.isFloat, n.doubleValue >= 0, n.doubleValue < Double(Int.max) else { return nil }
        return n.intValue
    }
    static func parse(_ raw: Any, snapshot: [String: Any], capture: String, context: SimulatorInspectorContext,
                      uiKit: [String: InspectorNode], assets: [String: InspectorAsset]) throws -> Self {
        func fail(_ r: String) -> InspectorFailure { .invalid("SwiftUI: " + r) }
        func verify(_ ok: Bool, _ r: String) throws { try require(ok, "SwiftUI: " + r) }
        // Validate JSON costs iteratively before recursive typed decoding.
        var stack: [(Any, Int)] = [(raw, 0)], count = 0, strings = 0
        while let (v, depth) = stack.popLast() {
            count += 1; try verify(count <= 200_000 && depth <= 128, "metadata budget exceeded")
            if let s = v as? String {
                strings += s.utf8.count
                try verify(s.utf8.count <= 256 * 1024 && strings <= 8 * 1024 * 1024, "string budget exceeded")
            } else if let d = v as? [String: Any] {
                try verify(d.count <= 8192, "object budget exceeded")
                for (k, val) in d { stack.append((k, depth + 1)); stack.append((val, depth + 1)) }
            } else if let a = v as? [Any] {
                try verify(a.count <= 8192, "array budget exceeded")
                for val in a { stack.append((val, depth + 1)) }
            }
        }
        guard let d = raw as? [String: Any], integer(d["schemaVersion"]) == 1, d.val("captureID") == capture,
              let scope: [String: Any] = snapshot.val("inspectionScope"), let joined: [String: Any] = d.val("inspectionScope"),
              NSDictionary(dictionary: scope).isEqual(to: joined), scope.val("deviceID") == context.deviceID,
              scope.val("displayID") == context.displayID, integer(scope["generation"]) != nil,
              ["bootIdentity", "presentation", "runtime"].allSatisfy({ (scope[$0] as? String)?.isEmpty == false }),
              let lifetime: [String: Any] = snapshot.val("processLifetime"), !lifetime.isEmpty,
              let rawHosts: [[String: Any]] = d.val("hosts"), rawHosts.count <= 64 else { throw fail("capture/scope/lifetime mismatch") }
        var nodes: [String: InspectorSwiftUINode] = [:], hosts: [String: InspectorSwiftUIHost] = [:], order: [String] = [], attrs = 0
        let states: Set = ["available", "empty", "unavailable", "error", "overbudget"]
        func checkAttr(_ raw: [String: Any], depth: Int = 0) throws {
            attrs += 1
            try verify(attrs <= 32768 && depth <= 64 && ["type", "readableType", "name"].allSatisfy { raw[$0] == nil || raw[$0] is String }
                       && (raw["flags"].map { integer($0).map { $0 <= Int(UInt32.max) } ?? false } ?? true), "invalid attribute")
            if let sub = raw["subattributes"] {
                guard let list = sub as? [[String: Any]] else { throw fail("invalid subattributes") }
                for c in list { try checkAttr(c, depth: depth + 1) }
            }
        }
        for h in rawHosts {
            guard let host: String = h.val("hostingNodeID"), let ui = uiKit[host], hosts[host] == nil,
                  let scene: String = h.val("sceneID"), !scene.isEmpty, ui.sceneID == scene,
                  let status: String = h.val("status"), states.contains(status), h["graphStatus"] != nil, h.isOptStr("reason"),
                  let rawNodes: [[String: Any]] = h.val("nodes"), rawNodes.count + nodes.count <= 4096, (status == "available") != rawNodes.isEmpty,
                  let rendering: [String: Any] = h.val("rendering"), let rStat: String = rendering.val("status"),
                  rStat != "empty", states.contains(rStat), rendering.val("representation") == "hostingSubtreeComposite",
                  rendering.isOptStr("reason") else { throw fail("invalid host/status") }
            var roots: [String] = [], kids: [String: [String]] = [:], active: [String] = []
            for (idx, n) in rawNodes.enumerated() {
                guard let id: String = n.val("id"), id == "swiftui:\(capture):\(host):\(idx)", uiKit[id] == nil, nodes[id] == nil,
                      let ord = integer(n["childOrdinal"]), let propsRaw: [[String: Any]] = n.val("properties"),
                      propsRaw.count <= 64 else { throw fail("invalid node identity/properties") }
                let parent: String, depth: Int
                if n["parentID"] is NSNull {
                    active = []; parent = host; depth = ui.depth + 1; try verify(ord == roots.count, "root ordinal"); roots.append(id)
                } else if let p: String = n.val("parentID"), let prior = nodes[p], prior.hostingNodeID == host {
                    guard let anc = active.firstIndex(of: p) else { throw fail("non-preorder serialized children") }
                    active = Array(active.prefix(anc + 1)); parent = p; depth = prior.depth + 1
                    try verify(ord == kids[p, default: []].count, "child ordinal"); kids[p, default: []].append(id)
                } else { throw fail("parent outside graph or forward/cyclic edge") }
                try verify(depth - ui.depth - 1 <= 64, "graph depth exceeded")
                var ids = Set<UInt32>(), props: [InspectorSwiftUIProperty] = []
                for p in propsRaw {
                    guard let num = integer(p["id"]), num <= Int(UInt32.max), ids.insert(UInt32(num)).inserted,
                          let a: [String: Any] = p.val("attribute") else { throw fail("invalid property ID/attribute") }
                    try checkAttr(a); props.append(.init(id: UInt32(num), attribute: try InspectorValue(a), original: try InspectorValue(p)))
                }
                nodes[id] = .init(id: id, parentID: parent, hostingNodeID: host, childOrdinal: ord, depth: depth, properties: props, children: [])
                active.append(id); order.append(id)
            }
            for (id, k) in kids { nodes[id]?.children = k }
            let drawn = rendering["drawHierarchyReturned"], asset: String? = rendering.val("assetID")
            try verify(rendering.isOptStr("assetID") && (drawn is NSNull || (drawn as? NSNumber)?.isBool == true), "invalid rendering metadata")
            if rStat == "available" {
                guard let asset, ui.assetID == asset, let a = assets[asset], a.nodeID == host,
                      a.representation == .hostingSubtreeComposite, (drawn as? NSNumber)?.boolValue == true else { throw fail("invalid composite asset join") }
            } else { try verify(rendering["assetID"] is NSNull, "failed rendering has asset") }
            hosts[host] = .init(hostingNodeID: host, sceneID: scene, status: status, reason: h.val("reason"),
                                graphStatus: try InspectorValue(h["graphStatus"]!), rendering: try InspectorValue(rendering), roots: roots, compositeAssetID: asset)
        }
        let joinedAssets = Set(hosts.values.compactMap(\.compositeAssetID))
        try verify(assets.values.allSatisfy { $0.representation != .hostingSubtreeComposite || joinedAssets.contains($0.id) }, "unjoined composite")
        return .init(scope: try InspectorValue(scope), processLifetime: try InspectorValue(lifetime), nodes: nodes, hosts: hosts, order: order)
    }
}

enum InspectorFailure: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let s) = self { s } else { nil } }
}
struct SimulatorInspectorContext: Equatable { let deviceID, displayID, targetID, targetLabel: String, presentationRevision: UInt64 }
/// The host binds the current app only after an explicit capture request and lifetime preflight.
struct SimulatorInspectorCapture { let context: SimulatorInspectorContext, payload: [String: Any] }
struct InspectorProperty { let name: String, value, fetchStatus: InspectorValue, format: String? }
enum InspectorRepresentation { case uiKitSelf, hostingSubtreeComposite }
struct InspectorAsset {
    let representation: InspectorRepresentation, id, nodeID, provenance: String, data: Data, width, height: Int
    static let maxEncoded = 4 * 1024 * 1024
    static func parse(_ id: String, _ d: [String: Any], captureID: String) throws -> InspectorAsset {
        let hdr: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]
        guard d.val("format") == "png", d.val("encoding") == "base64", d.val("captureID") == captureID,
              let node: String = d.val("nodeID"), let text: String = d.val("data"), text.utf8.count <= ((maxEncoded + 2) / 3) * 4,
              let bytes = Data(base64Encoded: text), bytes.count <= maxEncoded, bytes.count >= 33, bytes.starts(with: hdr) else {
            throw InspectorFailure.invalid("Invalid PNG envelope: \(id)")
        }
        func u32(_ i: Int) -> Int { bytes[i..<(i + 4)].reduce(0) { ($0 << 8) | Int($1) } }
        let w = u32(16), h = u32(20)
        try require((1...4096).contains(w) && (1...4096).contains(h) && d.val("pixelWidth") == w && d.val("pixelHeight") == h
                    && bytes[24] == 8 && [0, 2, 3, 4, 6].contains(bytes[25]) && bytes[26] == 0 && bytes[27] == 0 && bytes[28] <= 1,
                    "Unsupported PNG dimensions/format: \(id)")
        let rep: InspectorRepresentation = try (d.val("representation") as String?).map {
            try require($0 == "hostingSubtreeComposite" && d.val("descendantContent") == "all", "Unknown texture representation")
            return .hostingSubtreeComposite
        } ?? .uiKitSelf
        let prov = "\(d.val("sourceProperty") ?? "unknown") · descendants: \(d.val("descendantContent") ?? "unknown") · clipping unverified"
        return .init(representation: rep, id: id, nodeID: node, provenance: prov, data: bytes, width: w, height: h)
    }
}
struct InspectorNode {
    let id, className: String, parentID: String?, label: String, sceneID: String?, depth, siblingIndex: Int
    let children: [String], corners: [SIMD2<Float>], windowID, screenID: String?, properties: [InspectorProperty]
    let hidden: Bool?, alpha: Double?, assetID, unavailableReason, editToken: String?, editable: Set<String>
}
struct InspectorEditing { let inspectionID, ownerID, targetEpoch, registryState: String, expiresAt: Date }

struct SimulatorInspectorSnapshot {
    let swiftUI: InspectorSwiftUIGraph?, captureID, capturedAt: String, context: SimulatorInspectorContext
    let nodes: [String: InspectorNode], roots, order: [String], assets: [String: InspectorAsset]
    let editable: Set<String>, editing: InspectorEditing?, renderingLimitations: [String]
    var orderedNodes: [InspectorNode] { order.compactMap { nodes[$0] } }
    static func date(_ text: String) -> Date? {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
    static func parse(_ envelope: [String: Any], context: SimulatorInspectorContext) throws -> Self {
        let s: [String: Any] = envelope.val("content").flatMap { ($0 as [String: Any]).val("snapshot") } ?? envelope.val("snapshot") ?? envelope
        guard let capture: String = s.val("captureID"), !capture.isEmpty, let time: String = s.val("capturedAt"),
              let rawRoots: [[String: Any]] = s.val("roots") else { throw InspectorFailure.invalid("Missing capture identity/roots") }
        var nodes: [String: InspectorNode] = [:], order: [String] = [], seen = Set<String>()
        func parseNode(_ raw: [String: Any], parent: String?, depth: Int) throws -> String {
            guard depth <= 128, order.count < 10000, let id: String = raw.val("id"), !id.isEmpty, !id.hasPrefix("swiftui:"),
                  seen.insert(id).inserted, let name: String = raw.val("className"), raw.val("parentID") == parent else {
                throw InspectorFailure.invalid("Duplicate, cyclic, invalid or excessive hierarchy")
            }
            order.append(id)
            let geom: [String: Any]? = raw.val("geometry")
            var corners: [SIMD2<Float>] = []
            if let g = geom, let rc: [[Double]] = g.val("corners"), !rc.isEmpty {
                try require(g.val("coordinateSpace") == "UIScreen.fixedCoordinateSpace points" && rc.count == 4
                            && rc.allSatisfy { $0.count == 2 && $0.allSatisfy { $0.isFinite && abs($0) < 10_000_000 } }, "Invalid fixed-space corners")
                corners = rc.map { SIMD2(Float($0[0]), Float($0[1])) }
            }
            try require(raw["children"] == nil || raw["children"] is NSNull || raw["children"] is [[String: Any]], "Invalid children")
            let kids = try (raw.val("children") ?? [[String: Any]]()).map { try parseNode($0, parent: id, depth: depth + 1) }
            let props = try (raw.val("properties") ?? [[String: Any]]()).map { p in
                InspectorProperty(name: p.val("propertyName") ?? "Unknown", value: try InspectorValue(p["propertyValue"] ?? NSNull()),
                                  fetchStatus: try InspectorValue(p["fetchStatus"] ?? NSNull()), format: p.val("propertyFormat"))
            }
            let alpha = (raw["alpha"] as? NSNumber)?.doubleValue
            try require(alpha == nil || (alpha!.isFinite && (0...1).contains(alpha!)), "Invalid alpha")
            let hidden = (raw["hidden"] as? NSNumber).flatMap { $0.isBool ? $0.boolValue : nil }
            let screen: [String: Any]? = geom?.val("screen")
            nodes[id] = .init(id: id, className: name, parentID: parent, label: raw.val("accessibilityIdentifier") ?? raw.val("accessibilityLabel") ?? "",
                              sceneID: raw.val("sceneID"), depth: depth, siblingIndex: raw.val("siblingIndex") ?? 0, children: kids, corners: corners,
                              windowID: geom?.val("windowID"), screenID: screen?.val("id"), properties: props, hidden: hidden, alpha: alpha,
                              assetID: raw.val("assetID"), unavailableReason: raw.val("textureUnavailableReason"), editToken: raw.val("editToken"),
                              editable: Set(raw.val("editableProperties") ?? [String]()))
            return id
        }
        let roots = try rawRoots.map { try parseNode($0, parent: nil, depth: 0) }
        let rawAssets: [String: [String: Any]] = s.val("assets") ?? [:]
        try require(rawAssets.count <= 64, "Too many textures")
        var assets: [String: InspectorAsset] = [:], encoded = 0, decoded = 0
        for (id, raw) in rawAssets {
            let a = try InspectorAsset.parse(id, raw, captureID: capture)
            try require(nodes[a.nodeID]?.assetID == id, "Unknown or mismatched asset node")
            encoded += a.data.count; decoded += a.width * a.height * 4
            try require(encoded <= 16 * 1024 * 1024 && decoded <= 128 * 1024 * 1024, "Texture aggregate budget exceeded")
            assets[id] = a
        }
        try require(nodes.values.allSatisfy { $0.assetID == nil || assets[$0.assetID!]?.nodeID == $0.id }, "Missing asset join")
        let editing: InspectorEditing? = (s.val("editing") as [String: Any]?).flatMap { e in
            guard let id: String = e.val("inspectionID"), let own: String = e.val("ownerID"), let ep: String = e.val("targetEpoch"),
                  let st: String = e.val("registryState"), let exp = (e.val("expiresAt") as String?).flatMap(date),
                  !id.isEmpty, !own.isEmpty, !ep.isEmpty else { return nil }
            return .init(inspectionID: id, ownerID: own, targetEpoch: ep, registryState: st, expiresAt: exp)
        }
        let swiftUI = try s["swiftUI"].map { try InspectorSwiftUIGraph.parse($0, snapshot: s, capture: capture, context: context, uiKit: nodes, assets: assets) }
        try require(swiftUI != nil || assets.values.allSatisfy { $0.representation == .uiKitSelf }, "Composite requires SwiftUI host join")
        let caps: [String: Any] = s.val("capabilities") ?? [:]
        return .init(swiftUI: swiftUI, captureID: capture, capturedAt: time, context: context, nodes: nodes, roots: roots, order: order,
                     assets: assets, editable: Set(caps.val("editableProperties") ?? [String]()), editing: editing,
                     renderingLimitations: caps.val("renderingLimitations") ?? [])
    }
    func kind(_ id: String) -> InspectorNodeKind? { nodes[id] != nil ? .uiKit : swiftUI?.nodes[id] != nil ? .swiftUI : nil }
    func children(_ id: String) -> [String] { nodes[id].map { $0.children + (swiftUI?.hosts[id]?.roots ?? []) } ?? swiftUI?.nodes[id]?.children ?? [] }
    func parent(_ id: String) -> String? { nodes[id]?.parentID ?? swiftUI?.nodes[id]?.parentID }
    func title(_ id: String) -> String { nodes[id].map { "UIKit · \($0.className) \($0.label)" } ?? "SwiftUI · \((swiftUI?.nodes[id]?.typeName ?? "").prefix(500))" }
    // Ancestor composites include nested hosts and representables. Geometry stays available for selection.
    func paintsTexture(_ id: String) -> Bool {
        var next = nodes[id]?.parentID
        while let p = next { if swiftUI?.hosts[p]?.compositeAssetID != nil { return false }; next = nodes[p]?.parentID }
        return nodes[id] != nil
    }
    func visibleIDs(query: String) -> Set<String> {
        guard !query.isEmpty else { return Set(order + (swiftUI?.order ?? [])) }
        var ids = Set<String>()
        func include(_ id: String) { var n: String? = id; while let cur = n { ids.insert(cur); n = parent(cur) } }
        func contains(_ v: InspectorValue) -> Bool {
            switch v {
            case .array(let a): a.contains(where: contains)
            case .object(let d): d.contains { $0.key.localizedCaseInsensitiveContains(query) || contains($0.value) }
            default: v.text.localizedCaseInsensitiveContains(query)
            }
        }
        for n in nodes.values where "\(n.className) \(n.label) \(n.id)".localizedCaseInsensitiveContains(query) { include(n.id) }
        for n in (swiftUI?.nodes ?? [:]).values where n.id.localizedCaseInsensitiveContains(query) || n.properties.contains(where: { contains($0.original) }) { include(n.id) }
        return ids
    }
}

enum InspectorEditValue: Equatable {
    case hidden(Bool), alpha(Double)
    var property: String { if case .hidden = self { "hidden" } else { "alpha" } }
    var raw: Any { switch self { case .hidden(let b): b; case .alpha(let a): a } }
    var valid: Bool { if case .alpha(let a) = self { a.isFinite && (0...1).contains(a) } else { true } }
}
struct InspectorCommand {
    let operationID: UUID, captureID: String, inspection: InspectorEditing, editToken, property: String, expected, requested: InspectorEditValue
    var envelope: [String: Any] {
        ["operationID": operationID.uuidString, "captureID": captureID, "inspectionID": inspection.inspectionID, "ownerID": inspection.ownerID,
         "targetEpoch": inspection.targetEpoch, "editToken": editToken, "property": property, "expected": expected.raw, "value": requested.raw]
    }
}
struct InspectorReceipt {
    let operationID, status, outcome: String, cleanup, before, requested, observed: InspectorValue, undoToken: String?, needsRefresh: Bool
    init(_ d: [String: Any]) throws {
        guard let op: String = d.val("operationID"), let status: String = d.val("status") else { throw InspectorFailure.invalid("Missing mutation receipt") }
        operationID = op; self.status = status; outcome = d.val("mutationOutcome") ?? "uncertain"
        cleanup = try InspectorValue(d["cleanup"] ?? NSNull()); before = try InspectorValue(d["before"] ?? NSNull())
        requested = try InspectorValue(d["requested"] ?? NSNull()); observed = try InspectorValue(d["observed"] ?? NSNull())
        undoToken = d.val("undoToken"); needsRefresh = d.val("needsRefresh") ?? true
    }
}

// Main-thread state machine, also exercised without AppKit lifecycle.
final class SimulatorInspectorModel {
    private(set) var context: SimulatorInspectorContext, snapshot: SimulatorInspectorSnapshot?
    private(set) var selection: String?, generation: UInt64 = 0, pending: UUID?, stale = true, loading = false, receipt: InspectorReceipt?, receiptNode: String?
    private var forwardEditConsumed = false, pendingNode: String?, consumedSwiftUICaptures = Set<String>()
    var draft: (nodeID: String, value: InspectorEditValue)?
    init(context: SimulatorInspectorContext) { self.context = context }
    func invalidate(context: SimulatorInspectorContext? = nil) {
        generation &+= 1; pending = nil; pendingNode = nil; loading = false; stale = true; selection = nil; receipt = nil; receiptNode = nil; draft = nil
        if let context { self.context = context }
    }
    var canPrepareRecording: Bool {
        !stale && !loading && pending == nil && snapshot?.swiftUI?.hosts.values.contains {
            ($0.status == "empty" || $0.status == "unavailable") && $0.reason == "SwiftUI recording preparation required"
        } == true
    }
    func beginCapture() -> UInt64? { guard pending == nil else { return nil }; invalidate(); loading = true; return generation }
    @discardableResult func accept(_ snapshot: SimulatorInspectorSnapshot, generation: UInt64) -> Bool {
        guard self.generation == generation, snapshot.context == context, loading else { return false }
        if snapshot.swiftUI != nil { guard consumedSwiftUICaptures.count < 4096, consumedSwiftUICaptures.insert(snapshot.captureID).inserted else { return false } }
        self.snapshot = snapshot; forwardEditConsumed = false; loading = false; stale = false; selection = nil; draft = nil; return true
    }
    @discardableResult func acceptBoundCapture(_ snapshot: SimulatorInspectorSnapshot, generation: UInt64) -> Bool {
        guard self.generation == generation, loading, snapshot.context.deviceID == context.deviceID,
              snapshot.context.displayID == context.displayID, snapshot.context.presentationRevision == context.presentationRevision else { return false }
        context = snapshot.context; return accept(snapshot, generation: generation)
    }
    func select(_ id: String?) {
        selection = id.flatMap { id in
            guard let s = snapshot, let kind = s.kind(id) else { return nil }
            return kind == .swiftUI && (stale || loading || s.context != context) ? nil : id
        }
        if selection.flatMap({ snapshot?.kind($0) }) == .swiftUI { draft = nil }
    }
    private func liveEditing(now: Date) -> InspectorEditing? {
        guard !stale, !loading, pending == nil, let s = snapshot, s.context == context,
              let e = s.editing, e.expiresAt > now, ["active", "ready"].contains(e.registryState) else { return nil }
        return e
    }
    private func editTarget(_ prop: String, now: Date) -> (node: InspectorNode, editing: InspectorEditing, token: String)? {
        guard !forwardEditConsumed, let s = snapshot, let e = liveEditing(now: now), let id = selection, let n = s.nodes[id],
              let tok = n.editToken, !tok.isEmpty, !tok.hasPrefix("swiftui:"), s.editable.contains(prop), n.editable.contains(prop),
              prop == "hidden" ? n.hidden != nil : prop == "alpha" && n.alpha != nil else { return nil }
        return (n, e, tok)
    }
    func canEdit(_ property: String, now: Date = Date()) -> Bool { editTarget(property, now: now) != nil }
    func beginEdit(now: Date = Date()) -> InspectorCommand? {
        guard let d = draft, d.nodeID == selection, d.value.valid, let t = editTarget(d.value.property, now: now), let s = snapshot else { return nil }
        let exp: InspectorEditValue = switch d.value { case .hidden: .hidden(t.node.hidden!); case .alpha: .alpha(t.node.alpha!) }
        forwardEditConsumed = true
        return .init(operationID: beginOperation(node: t.node.id), captureID: s.captureID, inspection: t.editing,
                     editToken: t.token, property: d.value.property, expected: exp, requested: d.value)
    }
    func canRevert(now: Date = Date()) -> Bool { selection == receiptNode && receipt?.undoToken != nil && liveEditing(now: now) != nil }
    func beginRevert() -> UUID? { canRevert() ? beginOperation(node: selection) : nil }
    private func beginOperation(node: String?) -> UUID { let op = UUID(); pending = op; pendingNode = node; return op }
    @discardableResult func complete(_ receipt: InspectorReceipt, generation: UInt64, nodeID: String) -> Bool {
        guard self.generation == generation, pending?.uuidString == receipt.operationID, pendingNode == nodeID, snapshot?.nodes[nodeID] != nil else { return false }
        pending = nil; pendingNode = nil; self.receipt = receipt; receiptNode = nodeID; return true
    }
    func failOperation(generation: UInt64) { if self.generation == generation { pending = nil; pendingNode = nil } }
}

struct InspectorCamera {
    var yaw: Float = 0.25, pitch: Float = -0.12, zoom: Float = 1, explosion: Float = 12
    func matrix(nodes: [InspectorNode], aspect: Float) -> simd_float4x4 {
        let pts = nodes.flatMap(\.corners)
        let lo = pts.reduce(SIMD2<Float>(repeating: .greatestFiniteMagnitude), simd_min)
        let hi = pts.reduce(SIMD2<Float>(repeating: -.greatestFiniteMagnitude), simd_max)
        let center = pts.isEmpty ? .zero : (lo + hi) / 2, span = pts.isEmpty ? Float(800) : max(1, max(hi.x - lo.x, hi.y - lo.y))
        let depth = Float(nodes.map(\.depth).max() ?? 0) * explosion, dist = (span + depth) * 1.8 / max(0.1, min(zoom, 8))
        let near: Float = 0.1, far = max(10000, dist + span * 20 + depth * 10), f: Float = 2.41421356
        func trans(_ v: SIMD3<Float>) -> simd_float4x4 { var m = matrix_identity_float4x4; m.columns.3 = SIMD4(v, 1); return m }
        let proj = simd_float4x4(columns: (SIMD4(f / max(0.01, aspect), 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, far / (near - far), -1), SIMD4(0, 0, near * far / (near - far), 0)))
        let rot = simd_float4x4(simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0))) * simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
        return proj * trans(SIMD3(0, 0, -dist)) * rot * trans(SIMD3(-center.x, center.y, -depth / 2))
    }
    func clipCorners(_ node: InspectorNode, matrix: simd_float4x4) -> [SIMD4<Float>] {
        node.corners.map { matrix * SIMD4($0.x, -$0.y, Float(node.depth) * explosion, 1) }
    }
    static func clipped(_ input: [SIMD4<Float>]) -> [SIMD4<Float>] {
        let planes: [(SIMD4<Float>) -> Float] = [{ $0.x + $0.w }, { $0.w - $0.x }, { $0.y + $0.w }, { $0.w - $0.y }, { $0.z }, { $0.w - $0.z }]
        return planes.reduce(input) { prev, plane in
            guard var a = prev.last else { return [] }
            var out: [SIMD4<Float>] = [], da = plane(a)
            for b in prev {
                let db = plane(b)
                if (da >= 0) != (db >= 0) { out.append(a + (b - a) * (da / (da - db))) }
                if db >= 0 { out.append(b) }
                a = b; da = db
            }
            return out
        }
    }
    func projected(_ node: InspectorNode, matrix: simd_float4x4, size: SIMD2<Float>) -> [SIMD2<Float>] {
        Self.clipped(clipCorners(node, matrix: matrix)).compactMap { p in p.w > 0 ? SIMD2((p.x / p.w + 1) * size.x / 2, (1 - p.y / p.w) * size.y / 2) : nil }
    }
    static func contains(_ point: SIMD2<Float>, polygon: [SIMD2<Float>]) -> Bool {
        guard polygon.count >= 3, var a = polygon.last else { return false }
        var inside = false
        for b in polygon {
            if (a.y > point.y) != (b.y > point.y), point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            a = b
        }
        return inside
    }
    func ordered(_ nodes: [InspectorNode], matrix: simd_float4x4) -> [InspectorNode] {
        let depths = nodes.map { n -> Float in
            let p = clipCorners(n, matrix: matrix)
            return p.isEmpty ? 0 : p.reduce(0) { $0 + $1.z / max(0.0001, $1.w) } / Float(p.count)
        }
        return nodes.indices.sorted { depths[$0] == depths[$1] ? $0 < $1 : depths[$0] > depths[$1] }.map { nodes[$0] }
    }
}
