import AppKit

/// One executor for translator, tokens, lazy requests and retained sessions. Completion never uses it.
enum SimulatorAXExecutor {
    static let queue = DispatchQueue(label: "mac-cu.simulator-ax.owner", autoreleaseFrequency: .workItem)
    private static let key = DispatchSpecificKey<Bool>(), installed: Void = queue.setSpecific(key: key, value: true)
    static func sync<T>(_ body: () throws -> T) rethrows -> T {
        _ = installed; return DispatchQueue.getSpecific(key: key) == true ? try body() : try queue.sync(execute: body)
    }
}
final class SimulatorAXBudget {
    let deadline: DispatchTime; private let lock = NSLock(); private var stopped = false
    init(seconds: Double = 5) { deadline = .now() + min(60, max(0, seconds.isFinite ? seconds : 0)) }
    func cancel() { lock.withLock { stopped = true } }
    var cancelled: Bool { lock.withLock { stopped } }
    var expired: Bool { DispatchTime.now() >= deadline }
    func check() throws { if cancelled { throw ToolError("AX operation cancelled") }; if expired { throw ToolError("AX whole-operation deadline exceeded") } }
}
/// Callback owns only this terminal cell, never the session, token, device or bridge.
final class SimulatorAXReply {
    private let lock = NSLock(), done = DispatchSemaphore(value: 0); private var terminal = false, response: AnyObject?
    func finish(_ answer: AnyObject?) { lock.withLock { guard !terminal else { return }; terminal = true; response = answer; done.signal() } }
    func wait(_ budget: SimulatorAXBudget) -> AnyObject? {
        while !budget.cancelled && !budget.expired { if done.wait(timeout: min(budget.deadline, .now() + .milliseconds(10))) == .success { break } }
        return lock.withLock { terminal = true; defer { response = nil }; return (budget.cancelled || budget.expired) ? nil : response }
    }
}
enum SimulatorAXFailure: Error { case targetChanged, staleCapture, expiredCapture }
struct SimulatorAXLifetime: Equatable {
    let pid: Int32, startSeconds, startMicroseconds: UInt64, executable: String
    static func current(_ pid: Int32) throws -> Self {
        var info = proc_bsdinfo(); let sz = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sz) == sz else { throw ToolError("AX target lifetime unavailable") }
        guard let path = simulatorPidPath(pid) else { throw ToolError("AX executable unavailable") }
        return Self(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec, executable: path)
    }
    var dictionary: [String: Any] { ["pid": pid, "startSeconds": startSeconds, "startMicroseconds": startMicroseconds, "executable": executable] }
}
struct SimulatorAXScope: Equatable {
    let deviceID, deviceLifetime, presentation: String, generation: UInt64, runtime: String, qualifiedAXPDisplay: UInt32?
    var dictionary: [String: Any] {
        var d: [String: Any] = ["deviceID": deviceID, "deviceLifetime": deviceLifetime, "presentation": presentation, "generation": generation, "runtime": runtime]
        if let qualifiedAXPDisplay { d["axpDisplay"] = qualifiedAXPDisplay }; return d
    }
}
struct SimulatorAXDetail {
    let status: String, value: Any?, diagnostic: String
    init(_ r: SAXResult) {
        status = switch r.status {
        case .SAXOK: "available"; case .SAXNil: "nil"; case .SAXRedacted: "redacted"
        case .SAXUnsupportedABI, .SAXUnsupportedSelector, .SAXUnsupportedCapability: "unsupported"
        default: "failed"
        }
        let o = r.objectValue; value = (o is String || o is NSNumber || o is NSValue || o is [String]) ? o : nil; diagnostic = r.diagnostic
    }
    var boolValue: Bool? { status == "available" ? (value as? NSNumber)?.boolValue : nil }
    var isSafeSubrole: Bool { (status == "nil" || status == "available") && value as? String != "AXSecureTextField" }
    var dictionary: [String: Any] {
        var d: [String: Any] = ["status": status, "diagnostic": diagnostic]
        if let v = value as? NSValue { d["value"] = String(cString: v.objCType).contains("CGPoint") ? NSStringFromPoint(v.pointValue) : NSStringFromRect(v.rectValue) }
        else if let value { d["value"] = value }
        return d
    }
}
struct SimulatorAXNode {
    let nodeID: String, parentID: String?; var childIDs: [String]
    let row: SimulatorElement, sourceFrame: CGRect, details: [String: SimulatorAXDetail], typedValue: SimulatorAXValue?
    let customHandles: [String], customNames: [String: SimulatorAXDetail]; var capabilities: SimulatorAXCapabilities
    var dictionary: [String: Any] {
        var d = row.inspectionData
        d["nodeID"] = nodeID; d["parentID"] = parentID ?? NSNull(); d["childIDs"] = childIDs
        d["sourceFrame"] = ["x": sourceFrame.minX, "y": sourceFrame.minY, "width": sourceFrame.width, "height": sourceFrame.height]
        d["fields"] = details.mapValues(\.dictionary); d["capabilities"] = capabilities.dictionary; d["customActionHandles"] = customHandles
        d["customActions"] = customHandles.map { ["handle": $0, "name": customNames[$0]!.dictionary] as [String: Any] }
        if let typedValue { d["typedValue"] = typedValue.dictionary }; return d
    }
}
struct SimulatorAXSnapshot {
    let captureID: String, target: SimulatorAXLifetime, scope: SimulatorAXScope, started, finished: UInt64
    let nodes: [SimulatorAXNode], truncations: [String], qualificationFingerprint: [String: String]; var retentionSeconds: Double = 15
    var dictionary: [String: Any] {
        ["captureID": captureID, "target": target.dictionary, "scope": scope.dictionary, "startedMonotonicNS": started, "finishedMonotonicNS": finished,
         "expiresMonotonicNS": finished + UInt64(retentionSeconds * 1_000_000_000), "truncations": truncations,
         "nodes": nodes.map { var d = $0.dictionary; d["captureID"] = captureID; return d }, "qualificationFingerprint": qualificationFingerprint,
         "identityQualification": "retained capture objects; no identity guarantee across guest destruction"]
    }
}
struct SimulatorAXQualification {
    var fingerprint: [String: String] = [:], reason = "Unqualified runtime or native provenance", verifiedRuntime: String?, verifiedExecutable: String?
    var semanticActions = false, exactGuestIdentity = false, clearProtection = false, pointMapping = false, valueDomain: ((SimulatorAXValue) -> Bool)?
    func matches(runtime: String, executable: String) -> Bool { verifiedRuntime == runtime && verifiedExecutable == executable }
}
struct SimulatorAXCapabilities { let operations, reasons: [String]; var dictionary: [String: Any] { ["operations": operations, "reasons": reasons] } }

/// Closed, internal product policy. The runtime string encodes identifier AND build, never name.
enum SimulatorAXProductProfile {
    static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2|24B114"
    static let axpImage = "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation"
    static let coreImage = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
    static func canonicalImage(_ path: String) -> String {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        for _ in 0..<8 {
            guard let t = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
                return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
            }
            url = (t.hasPrefix("/") ? URL(fileURLWithPath: t) : url.deletingLastPathComponent().appendingPathComponent(t)).standardizedFileURL
        }
        return ""
    }
    static func select(runtime actual: String, executable: String, metadata: [String: String]) -> SimulatorAXQualification {
        let expected = ["architecture": "arm64", "hostBuild": "26B123", "xcodeVersion": "27.2", "xcodeBuild": "27B48",
                        "axpImage": canonicalImage(axpImage), "axpID": "com.apple.accessibility.AccessibilityPlatformTranslation", "axpVersion": "591.4.5",
                        "coreImage": canonicalImage(coreImage), "coreID": "com.apple.CoreSimulator", "coreVersion": "1174.20", "receiverImages": "verified"]
        guard actual == runtime else { return SimulatorAXQualification(reason: "Runtime identifier/build is not qualified") }
        guard metadata == expected, executable.hasPrefix("/"), !executable.contains("\0"), executable.utf8.count < 4096 else {
            return SimulatorAXQualification(reason: "Host, selected Xcode or loaded framework provenance is unavailable or unqualified")
        }
        return SimulatorAXQualification(fingerprint: metadata.merging(["runtime": actual]) { _, n in n },
            reason: "Qualified short-lived retained-wrapper actions; point mapping unavailable", verifiedRuntime: actual, verifiedExecutable: executable,
            semanticActions: true, exactGuestIdentity: true, clearProtection: true, valueDomain: { if case .string(let s) = $0 { return s.utf16.count < 128 }; return false })
    }
    static func capabilities(_ node: SimulatorAXNode, qualification q: SimulatorAXQualification, runtime: String, executable: String, complete: Bool) -> SimulatorAXCapabilities {
        let checks: [(Bool, String)] = [
            (q.semanticActions && q.exactGuestIdentity && q.matches(runtime: runtime, executable: executable), q.reason),
            (node.details["role"]?.status == "available" && !node.row.role.isEmpty, "Node role is unavailable"),
            (complete, "Capture traversal is incomplete or truncated"),
            (q.clearProtection && node.details["protection"]?.boolValue == false, "Guest protection is unknown or protected"),
            (node.details["subrole"]?.isSafeSubrole == true, "Secure or unknown subrole"),
            (node.details["enabled"]?.boolValue == true, "Node is disabled or enabled state is unknown")]
        if let (_, why) = checks.first(where: { !$0.0 }) { return SimulatorAXCapabilities(operations: [], reasons: [why]) }
        var ops = node.details["actions"]?.status == "available"
            ? [("AXPress", "press"), ("AXIncrement", "increment"), ("AXDecrement", "decrement")].compactMap { node.row.supportedActions.contains($0.0) ? $0.1 : nil } : []
        if !node.customHandles.isEmpty { ops.append("custom") }
        var reasons: [String] = []
        if let v = node.typedValue, q.valueDomain?(v) == true, node.details["valueSettable"]?.boolValue == true { ops.append("setValue") }
        else { reasons.append("Value is outside the qualified domain or is not currently settable") }
        if ops.isEmpty { reasons.append("No supported operation is currently available") }
        return SimulatorAXCapabilities(operations: ops, reasons: reasons)
    }
}

struct SimulatorAXBackend {
    let begin: (SimulatorAXBudget) -> Void, root: () throws -> NSObject, current: () throws -> (SimulatorAXLifetime, SimulatorAXScope)
    let read: (SAXField, NSObject, SAXProtection) throws -> SAXResult, dispatch: (SAXAction, NSObject) -> SAXResult
    let settable: (NSObject, SAXProtection) -> SAXResult, setValue: (Any, NSObject, SAXProtection) -> SAXResult
    let custom: (NSAccessibilityCustomAction, NSObject) -> SAXResult, point: (CGPoint) throws -> NSObject
    let release: () -> Void, normalize: (CGRect, Int, Int32) -> CGRect, screen: CGSize, qualification: SimulatorAXQualification
}
enum SimulatorAXOperation { case press, increment, decrement, customAction(String), setValue(expected: SimulatorAXValue, new: SimulatorAXValue), restore(receipt: String) }
struct SimulatorAXActionRequest { let captureID, nodeID: String, operation: SimulatorAXOperation }
struct SimulatorAXActionResult {
    let state, delivery: String; var readback: SimulatorAXValue? = nil, receipt: String? = nil
    var dictionary: [String: Any] {
        var d: [String: Any] = ["state": state, "delivery": delivery]
        if let readback { d["readback"] = readback.dictionary }; if let receipt { d["restoreReceipt"] = receipt }; return d
    }
}

final class SimulatorAXInspectionService {
    static let shared = SimulatorAXInspectionService()
    private struct Session { let snapshot: SimulatorAXSnapshot, backend: SimulatorAXBackend, expires: DispatchTime, objects: [NSObject], custom: [String: NSAccessibilityCustomAction] }
    private struct Receipt { let capture, node: String, before, after: SimulatorAXValue }
    private static let captureFields: [(String, SAXField)] = [
        ("role", .role), ("label", .label), ("identifier", .identifier), ("subrole", .subrole), ("value", .value),
        ("help", .help), ("enabled", .enabled), ("protection", .protectedContent), ("actions", .actions),
        ("frame", .frame), ("activationPoint", .activationPoint), ("parent", .parent), ("children", .children), ("customActions", .customActions)]
    private let retentionSeconds: Double; private var sessions: [String: Session] = [:], receipts: [String: Receipt] = [:]
    init(retentionSeconds: Double = 15) { self.retentionSeconds = min(15, max(0.001, retentionSeconds)) }

    func invalidate(_ id: String) {
        SimulatorAXExecutor.sync { sessions.removeValue(forKey: id)?.backend.release(); receipts = receipts.filter { $0.value.capture != id } }
    }
    func invalidateAll() { SimulatorAXExecutor.sync { Array(sessions.keys).forEach(invalidate) } }
    func withLegacyObjects<T>(_ id: String, budget: SimulatorAXBudget, _ body: ([NSObject]) throws -> T) throws -> T {
        try SimulatorAXExecutor.sync { let s = try current(id, budget), r = try body(s.objects); try budget.check(); return r }
    }
    private func guarded<T>(_ id: String, _ body: () throws -> T) throws -> T { do { return try body() } catch { invalidate(id); throw error } }

    func capture(backend: SimulatorAXBackend, budget: SimulatorAXBudget = SimulatorAXBudget(), maxNodes: Int = 600, maxDepth: Int = 40) throws -> SimulatorAXSnapshot {
        try SimulatorAXExecutor.sync {
            let started = DispatchTime.now().uptimeNanoseconds; var retained = false
            defer { if !retained { backend.release(); invalidateAll() } }
            backend.begin(budget); try budget.check()
            let (target, scope) = try backend.current()
            for (id, s) in sessions where s.snapshot.scope.deviceID == scope.deviceID { invalidate(id) }
            let root = try backend.root(), id = UUID().uuidString, prot: SAXProtection = backend.qualification.clearProtection ? .clear : .unknown
            var nodes: [SimulatorAXNode] = [], objects: [NSObject] = [], seen = Set<ObjectIdentifier>()
            var custom: [String: NSAccessibilityCustomAction] = [:], truncs: [String] = []
            func bounded<T>(_ body: () throws -> T) throws -> T { try budget.check(); let v = try body(); try budget.check(); return v }
            func visit(_ obj: NSObject, _ parent: String?, _ depth: Int) throws -> String? {
                try budget.check()
                guard nodes.count < min(1024, max(1, maxNodes)), depth < min(64, max(1, maxDepth)) else { truncs.append("node/depth limit"); return nil }
                guard seen.insert(ObjectIdentifier(obj)).inserted else { truncs.append("cycle/shared wrapper"); return nil }
                let nodeID = UUID().uuidString, idx = nodes.count
                var det: [String: SimulatorAXDetail] = [:], kids: [NSObject] = [], rawCust: [NSAccessibilityCustomAction] = []
                for (name, field) in Self.captureFields {
                    let safe = field != .value || det["subrole"]?.isSafeSubrole == true
                    let r = try bounded { try backend.read(field, obj, safe ? prot : .unknown) }
                    if r.status == .SAXLimitExceeded { truncs.append("field collection/value limit") }
                    if field == .children && r.status != .SAXOK && r.status != .SAXNil { truncs.append("children unavailable") }
                    if r.status == .SAXException { throw ToolError("AX transport exception; capture invalidated") }
                    det[name] = SimulatorAXDetail(r)
                    if r.status == .SAXOK {
                        if field == .children { kids = r.objectValue as? [NSObject] ?? [] }
                        else if field == .customActions { rawCust = r.objectValue as? [NSAccessibilityCustomAction] ?? [] }
                    }
                }
                if backend.qualification.semanticActions, prot == .clear, det["subrole"]?.isSafeSubrole == true {
                    det["valueSettable"] = SimulatorAXDetail(try bounded { backend.settable(obj, prot) })
                }
                let frame = (det["frame"]?.value as? NSValue)?.rectValue ?? .zero
                let role = det["role"]?.value as? String ?? "", val = SimulatorAXValue(det["value"]?.value)
                var handles: [String] = [], names: [String: SimulatorAXDetail] = [:]
                for act in rawCust {
                    guard custom.count < 1024 else { truncs.append("custom-action limit"); break }
                    let h = UUID().uuidString; custom[h] = act; handles.append(h); names[h] = SimulatorAXDetail(SimulatorAXAdapter.customActionName(act))
                }
                var row = SimulatorElement(role: role.hasPrefix("AX") ? String(role.dropFirst(2)) : role, label: det["label"]?.value as? String ?? "",
                                           identifier: det["identifier"]?.value as? String ?? "", value: val.map { String(describing: $0.object) } ?? "",
                                           frame: backend.normalize(frame, depth, target.pid), depth: depth, screen: backend.screen)
                row.supportedActions = det["actions"]?.value as? [String] ?? []; row.enabled = det["enabled"]?.boolValue
                nodes.append(SimulatorAXNode(nodeID: nodeID, parentID: parent, childIDs: [], row: row, sourceFrame: frame, details: det, typedValue: val,
                                             customHandles: handles, customNames: names, capabilities: SimulatorAXCapabilities(operations: [], reasons: ["Capture pending"])))
                objects.append(obj); nodes[idx].childIDs = try kids.compactMap { try visit($0, nodeID, depth + 1) }; return nodeID
            }
            _ = try visit(root, nil, 0); try budget.check()
            let (nowTarget, nowScope) = try backend.current()
            guard target == nowTarget, scope == nowScope else { throw SimulatorAXFailure.targetChanged }
            guard sessions.count < 4 else { throw ToolError("AX retained-session limit") }
            for i in nodes.indices {
                nodes[i].capabilities = SimulatorAXProductProfile.capabilities(nodes[i], qualification: backend.qualification, runtime: scope.runtime, executable: target.executable, complete: truncs.isEmpty)
            }
            let snap = SimulatorAXSnapshot(captureID: id, target: target, scope: scope, started: started, finished: DispatchTime.now().uptimeNanoseconds,
                                           nodes: nodes, truncations: Array(Set(truncs)).sorted(), qualificationFingerprint: backend.qualification.fingerprint, retentionSeconds: retentionSeconds)
            sessions[id] = Session(snapshot: snap, backend: backend, expires: .now() + retentionSeconds, objects: objects, custom: custom); retained = true
            SimulatorAXExecutor.queue.asyncAfter(deadline: .now() + retentionSeconds) { [weak self] in self?.invalidate(id) }
            return snap
        }
    }
    private func current(_ id: String, _ budget: SimulatorAXBudget) throws -> Session {
        try budget.check(); guard let s = sessions[id] else { throw SimulatorAXFailure.staleCapture }
        return try guarded(id) {
            s.backend.begin(budget); guard DispatchTime.now() < s.expires else { throw SimulatorAXFailure.expiredCapture }
            let (t, sc) = try s.backend.current(); guard t == s.snapshot.target, sc == s.snapshot.scope else { throw SimulatorAXFailure.targetChanged }
            try budget.check(); return s
        }
    }
    func point(captureID: String, point: CGPoint, budget: SimulatorAXBudget = SimulatorAXBudget()) throws -> [String: Any] {
        try SimulatorAXExecutor.sync {
            let s = try current(captureID, budget)
            guard s.backend.qualification.matches(runtime: s.snapshot.scope.runtime, executable: s.snapshot.target.executable),
                  s.backend.qualification.pointMapping, s.snapshot.scope.qualifiedAXPDisplay != nil else {
                return ["state": "unsupported", "reason": "No qualified presentation-to-AXP display mapping", "rectangleCandidates": "separate fallback"]
            }
            return try guarded(captureID) {
                let hit = try s.backend.point(point); _ = try current(captureID, budget)
                let m = s.objects.indices.filter { s.objects[$0] === hit }
                guard m.count == 1 else { return ["state": "unsupported", "reason": "Hit wrapper has no unique capture binding"] }
                return ["state": "available", "nodeID": s.snapshot.nodes[m[0]].nodeID, "captureID": captureID]
            }
        }
    }
    func action(_ req: SimulatorAXActionRequest, budget: SimulatorAXBudget = SimulatorAXBudget()) throws -> SimulatorAXActionResult {
        try SimulatorAXExecutor.sync {
            let s = try current(req.captureID, budget), q = s.backend.qualification
            guard q.matches(runtime: s.snapshot.scope.runtime, executable: s.snapshot.target.executable), q.semanticActions, q.exactGuestIdentity,
                  s.snapshot.truncations.isEmpty, let idx = s.snapshot.nodes.firstIndex(where: { $0.nodeID == req.nodeID }) else {
                return SimulatorAXActionResult(state: "unsupported", delivery: "notEntered")
            }
            let obj = s.objects[idx], node = s.snapshot.nodes[idx], prot: SAXProtection = q.clearProtection ? .clear : .unknown
            func read(_ f: SAXField) throws -> SAXResult {
                try budget.check(); let r = try s.backend.read(f, obj, prot); try budget.check()
                if r.status == .SAXException { throw ToolError("AX exception") }; return r
            }
            var seen = Set<ObjectIdentifier>(), hits = 0, count = 0
            func resolve(_ o: NSObject, _ d: Int) throws {
                try budget.check(); count += 1
                guard count <= 1024, d < 64, seen.insert(ObjectIdentifier(o)).inserted else { throw ToolError("AX ambiguous or truncated current traversal") }
                if o === obj { hits += 1 }
                let r = try s.backend.read(.children, o, prot); guard r.status == .SAXOK || r.status == .SAXNil else { throw ToolError("AX current traversal failed") }
                for c in r.objectValue as? [NSObject] ?? [] { try resolve(c, d + 1) }
            }
            return try guarded(req.captureID) {
                try resolve(s.backend.root(), 0); guard hits == 1 else { throw ToolError("AX stale or ambiguous target") }
                guard (try read(.enabled).objectValue as? NSNumber)?.boolValue == true else { throw ToolError("AX disabled") }
                let actions = try read(.actions).objectValue as? [String] ?? []
                guard prot == .clear, (try read(.protectedContent).objectValue as? NSNumber)?.boolValue == false else { throw ToolError("AX protection unknown or protected") }
                guard SimulatorAXDetail(try read(.subrole)).isSafeSubrole else { throw ToolError("AX secure or unknown subrole") }
                let before = SimulatorAXValue(try read(.value).objectValue); var op = req.operation
                if case .restore(let h) = op {
                    guard let r = receipts.removeValue(forKey: h), r.capture == req.captureID, r.node == req.nodeID else { throw ToolError("AX invalid restore receipt") }
                    op = .setValue(expected: r.after, new: r.before)
                }
                var expected: SimulatorAXValue?, new: SimulatorAXValue?; let exec: () -> SAXResult
                switch op {
                case .setValue(let old, let val):
                    guard prot == .clear, let dom = q.valueDomain, old.kind == val.kind, dom(old), dom(val), before == old, val.isValid, old.isValid else {
                        throw ToolError("AX value type/domain/expected mismatch")
                    }
                    if old == val { return SimulatorAXActionResult(state: "noChange", delivery: "notEntered", readback: old) }
                    let set = s.backend.settable(obj, prot)
                    guard set.status == .SAXOK, (set.objectValue as? NSNumber)?.boolValue == true else { throw ToolError("AX value not settable") }
                    expected = old; new = val; exec = { s.backend.setValue(val.object, obj, prot) }
                case .press, .increment, .decrement:
                    let (ad, sax): (String, SAXAction) = switch op { case .press: ("AXPress", .press); case .increment: ("AXIncrement", .increment); default: ("AXDecrement", .decrement) }
                    guard actions.contains(ad) else { throw ToolError("\(ad) unavailable") }; exec = { s.backend.dispatch(sax, obj) }
                case .customAction(let h):
                    guard node.customHandles.contains(h), let act = s.custom[h] else { throw ToolError("AX stale custom action") }; exec = { s.backend.custom(act, obj) }
                case .restore: throw ToolError("AX restore invalid")
                }
                _ = try current(req.captureID, budget)
                if let expected, SimulatorAXValue(try read(.value).objectValue) != expected { throw ToolError("AX expected value changed before write") }
                let res = exec()
                if res.status == .SAXException || res.mutationOutcome == .uncertain || budget.cancelled || budget.expired {
                    invalidate(req.captureID); return SimulatorAXActionResult(state: "outcomeUncertain", delivery: "uncertain")
                }
                guard res.mutationOutcome == .dispatched else { return SimulatorAXActionResult(state: "rejected", delivery: "notDispatched") }
                do {
                    _ = try current(req.captureID, budget)
                    let rb = try read(.value), after = rb.status == .SAXOK ? SimulatorAXValue(rb.objectValue) : nil
                    if new != nil && after == nil { throw ToolError("AX setter readback unavailable; delivery uncertain") }
                    _ = try current(req.captureID, budget); var receipt: String?
                    if let new, after == new, let expected {
                        let id = UUID().uuidString; receipts[id] = Receipt(capture: req.captureID, node: req.nodeID, before: expected, after: new); receipt = id
                    }
                    let state = new != nil ? (after == new ? "postconditionObserved" : (after == before ? "noChange" : "postconditionMismatch"))
                        : (after == nil ? "deliveredNoReadback" : "deliveredReadback")
                    return SimulatorAXActionResult(state: state, delivery: "dispatched", readback: after, receipt: receipt)
                } catch { invalidate(req.captureID); return SimulatorAXActionResult(state: "outcomeUncertain", delivery: "dispatched") }
            }
        }
    }
}
