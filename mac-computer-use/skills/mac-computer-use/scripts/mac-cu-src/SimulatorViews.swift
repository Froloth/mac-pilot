import Foundation

struct SimulatorViewCaptureTarget {
    let pid: Int32, start: [UInt64], path: String, deviceID: String
    var json: [String: Any] { ["pid": pid, "start": start, "path": path, "deviceID": deviceID.uppercased()] }
}
final class SimulatorViewCaptureCancellation {
    private let lock = NSLock(); private var value = false
    func cancel() { lock.withLock { value = true } }
    var isCancelled: Bool { lock.withLock { value } }
}
struct SimulatorViewCaptureRequest {
    let target: SimulatorViewCaptureTarget; var query = "", validationOnly = false, validationTextureProbe = false
}
enum SimulatorViewCaptureStatus: String {
    case success, unavailable, unsupported, cancelled, timeout, invalidRequest, invalidResponse
    case identityUnknown, identityChanged, targetUnavailable, ownershipFailed, expressionError, cleanupFailed, failed
    case noChange, rejected, conflict, expired, busy, outcomeUncertain, resultUnavailable, undoConflict
    case ownershipConflict, keyCollision, capacityExceeded, unsafeEntry
}
struct SimulatorViewCaptureResult {
    let status: SimulatorViewCaptureStatus, content: [String: Any]
    init(_ content: [String: Any]) throws {
        guard let raw = content["status"] as? String, let status = SimulatorViewCaptureStatus(rawValue: raw),
              JSONSerialization.isValidJSONObject(content) else { throw ToolError("Invalid UIKit capture result.") }
        self.status = status; self.content = content
    }
}

private func writePrivateFile(_ url: URL, contents: Data? = nil, error: String? = nil) throws {
    let ok = FileManager.default.createFile(atPath: url.path, contents: contents, attributes: [.posixPermissions: 0o600])
    if !ok, let error { throw ToolError(error) }
}
private func simulatorViewCaptureHelper(arguments: [String], cancellation: SimulatorViewCaptureCancellation,
                                        folder: URL) throws -> [String: Any] {
    guard !Thread.isMainThread else { throw ToolError("UIKit capture must run off the main thread.") }
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let candidates = [Bundle.main.resourceURL?.appendingPathComponent("view-capture/capture.py"),
                      exe.deletingLastPathComponent().appendingPathComponent("view-capture/capture.py")].compactMap { $0 }
    guard let resource = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
        throw ToolError("UIKit capture resource is unavailable. Build with the canonical setup resources.")
    }
    let output = folder.appendingPathComponent("result.json"); try writePrivateFile(output)
    let handle = try FileHandle(forWritingTo: output); defer { try? handle.close() }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun"); p.arguments = ["python3", "-I", resource.path] + arguments
    p.standardOutput = handle; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
    p.environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("PYTHON") && !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("MAC_CU_")
    }
    let deadline = Date().addingTimeInterval(160); try p.run(); var forced = false
    while p.isRunning {
        if cancellation.isCancelled { try? writePrivateFile(folder.appendingPathComponent("cancel"), contents: Data()) }
        if Date() >= deadline {
            p.terminate(); let grace = Date().addingTimeInterval(3)
            while p.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.025) }
            if p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL) }
            forced = true; break
        }
        Thread.sleep(forTimeInterval: 0.025)
    }
    p.waitUntilExit()
    if forced { throw ToolError("Capture supervisor exceeded cleanup deadline; recovery is unverified. Evidence: \(folder.path)") }
    let size = (try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.intValue ?? 0
    guard size <= 32 * 1024 * 1024, let value = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? [String: Any],
          value["status"] is String else { throw ToolError("Invalid UIKit capture helper response.") }
    return value
}
private func simulatorViewCaptureFolder() throws -> URL {
    guard let tmp = realpath(FileManager.default.temporaryDirectory.path, nil) else {
        throw ToolError("Cannot resolve private capture temporary directory.")
    }
    defer { free(tmp) }
    let folder = URL(fileURLWithPath: String(cString: tmp)).appendingPathComponent("mac-cu-views-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return folder
}

/// Read-only identity probe. This does not attach, launch, stop or resume the app.
func simulatorViewCaptureTarget(pid: Int32, deviceID: String) throws -> SimulatorViewCaptureTarget {
    do {
        let i = try SimulatorTargetIdentity.read(pid: pid, deviceID: deviceID)
        return SimulatorViewCaptureTarget(pid: i.pid, start: i.start, path: i.path, deviceID: i.deviceID)
    } catch { throw ToolError(String(describing: error)) }
}

/// Production backend, disabled for ordinary apps.
func simulatorCaptureViews(_ request: SimulatorViewCaptureRequest,
                           cancellation: SimulatorViewCaptureCancellation = .init()) throws -> SimulatorViewCaptureResult {
    let t = request.target
    guard t.pid > 0, t.start.count == 2, t.start[0] > 0, t.start[1] < 1_000_000, t.path.hasPrefix("/"), !t.path.contains("\0"),
          UUID(uuidString: t.deviceID) != nil, request.query.utf8.count <= 1024, !request.query.contains("\0") else {
        throw ToolError("Invalid UIKit capture request.")
    }
    guard !request.validationTextureProbe || request.validationOnly else { throw ToolError("Texture probe requires fixture validation.") }
    if !request.validationOnly {
        return try SimulatorViewCaptureResult(["schemaVersion": 1, "status": "unavailable", "verified": false, "overlayEnabled": false,
            "message": "UIKit capture is unverified and disabled for ordinary apps.", "target": t.json])
    }
    let folder = try simulatorViewCaptureFolder(), file = folder.appendingPathComponent("request.json")
    var succeeded = false; defer { if succeeded { try? FileManager.default.removeItem(at: folder) } }
    var wire: [String: Any] = ["schemaVersion": 1, "target": t.json, "query": request.query, "validationOnly": request.validationOnly]
    if request.validationTextureProbe { wire["validationTextureProbe"] = true }
    try writePrivateFile(file, contents: try JSONSerialization.data(withJSONObject: wire), error: "Cannot create private capture request.")
    var result = try simulatorViewCaptureHelper(arguments: ["--capture", file.path], cancellation: cancellation, folder: folder)
    if result["status"] as? String == "success" {
        guard let groups = (result["hierarchy"] as? [String: Any])?["topLevelGroups"] as? [String: Any],
              let captureID = result["captureID"] as? String, let time = result["captureTime"] as? String else {
            throw ToolError("Invalid UIKit hierarchy result. Evidence: \(folder.path)")
        }
        var snap = try simulatorViewHierarchySnapshot(
            groups: groups, pid: t.pid, captureID: captureID, capturedAt: time, geometry: result["geometry"] as? [String: Any]
        )
        let limit = "Runtime bounds corners in UIScreen.fixedCoordinateSpace points; clipping and LCD alignment unverified."
        snap.merge(["processLifetime": t.json, "screenGeometry": result["geometry"] ?? NSNull(),
                    "verified": false, "overlayEnabled": false, "coordinateLimit": limit]) { _, new in new }
        let secs = Int((result["elapsedSeconds"] as? Double ?? 0).rounded())
        result["snapshot"] = snap
        result["text"] = simulatorViewsText(groups: groups, pid: t.pid, query: request.query, seconds: secs)
        succeeded = true
    } else { result["evidenceDirectory"] = folder.path }
    return try SimulatorViewCaptureResult(result)
}

func simulatorViews(pid: Int32, deviceID: String, query: String) throws -> SimulatorViewCaptureResult {
    guard pid > 0, UUID(uuidString: deviceID) != nil, query.utf8.count <= 1024, !query.contains("\0") else {
        throw ToolError("Invalid UIKit views request.")
    }
    return try SimulatorViewCaptureResult(["schemaVersion": 1, "status": "unavailable", "verified": false, "overlayEnabled": false,
        "pid": pid, "deviceID": deviceID, "message": "UIKit capture is unverified and disabled. Isolated fixture validation is required."])
}

func simulatorViewsText(groups: [String: Any], pid: Int32, query: String, seconds: Int, maxLines: Int = 400) -> String {
    let attrs = ("left right top bottom leading trailing width height centerX centerY lastBaseline firstBaseline "
        + "leftMargin rightMargin topMargin bottomMargin leadingMargin trailingMargin centerXWithinMargins centerYWithinMargins")
        .split(separator: " ")
    func val(_ o: [String: Any], _ k: String) -> Any? {
        (o["properties"] as? [[String: Any]])?.first { $0["propertyName"] as? String == k }?["propertyValue"]
    }
    func num(_ a: Any?) -> Double? { (a as? String).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }
    func short(_ n: Double) -> String { String(format: n == n.rounded() ? "%.0f" : "%.1f", n) }
    func objs(_ c: Any?) -> [[String: Any]] {
        ((c as? [String: Any])?["debugHierarchyObjects"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }
    var constraints: [String: [String]] = [:], ids = Set<String>(), lines: [String] = []
    func collect(_ any: Any?) {
        if let list = any as? [Any] { list.forEach(collect); return }
        guard let o = any as? [String: Any] else { return }
        if let id = o["objectID"] as? String, o["className"] is String { ids.insert(id) }
        o.values.forEach { if $0 is [Any] || $0 is [String: Any] { collect($0) } }
    }
    collect(groups)
    for c in objs(groups["com.apple.UIKit.NSLayoutConstraint"]) {
        guard val(c, "active") as? String != "0", let first = val(c, "firstItem") as? [String: Any],
              let firstAddr = first["memoryAddress"] as? String else { continue }
        let attr: (String) -> String = {
            let n = Int(val(c, $0) as? String ?? "") ?? 0
            return (1...attrs.count).contains(n) ? String(attrs[n - 1]) : "attribute(\(n))"
        }
        var line = "\(attr("firstAttribute")) \([-1: "<=", 0: "=", 1: ">="][Int(val(c, "relation") as? String ?? "0") ?? 0] ?? "?") "
        if let sec = val(c, "secondItem") as? [String: Any], let addr = sec["memoryAddress"] as? String {
            let other = addr == firstAddr ? "self" : "\((sec["className"] as? String ?? "?").split(separator: ".").last ?? "")(\(addr))"
            line += "\(other).\(attr("secondAttribute"))"
            if let m = num(val(c, "multiplier")), m != 1 { line += " × \(short(m))" }
            if let k = num(val(c, "constant")), k != 0 { line += k > 0 ? " + \(short(k))" : " − \(short(-k))" }
        } else { line += short(num(val(c, "constant")) ?? 0) }
        if let p = num(val(c, "priority")), p != 1000 { line += " @\(short(p))" }
        if let id = val(c, "identifier") as? String, !id.isEmpty { line += " id=\(id)" }
        constraints[firstAddr, default: []].append(line)
    }
    let wanted = query.lowercased()
    func describe(_ v: [String: Any], depth: Int, inMatch: Bool) {
        let id = v["objectID"] as? String ?? "?", cls = v["className"] as? String ?? "?"
        let ident = val(v, "accessibilityIdentifier") as? String ?? "", label = val(v, "accessibilityLabel") as? String ?? ""
        let matches = inMatch || wanted.isEmpty || [cls, ident, label].contains { $0.lowercased().contains(wanted) }
        if matches {
            guard lines.count < maxLines else { return }
            var line = String(repeating: "  ", count: depth) + "\(cls) (\(id))"
            if let f = (val(v, "frame") as? [Any])?.compactMap(num), f.count == 4 {
                line += " \(short(f[0])),\(short(f[1])) \(short(f[2]))×\(short(f[3]))"
            }
            if val(v, "hidden") as? String == "1" { line += " hidden" }
            if let a = num(val(v, "alpha")), a < 1 { line += " alpha=\(short(a))" }
            if !ident.isEmpty { line += " id=\(ident)" }
            if !label.isEmpty { line += " \"\(label.prefix(60))\"" }
            if let t = val(v, "text") as? String, !t.isEmpty { line += " text=\"\(t.prefix(60))\"" }
            lines.append(line)
            for c in constraints[id] ?? [] where lines.count < maxLines { lines.append(String(repeating: "  ", count: depth + 1) + "| " + c) }
        }
        objs(v["childGroup"]).forEach { describe($0, depth: matches ? depth + 1 : depth, inMatch: matches && !wanted.isEmpty) }
    }
    objs(groups["com.apple.UIKit.UIWindow"]).forEach { describe($0, depth: 0, inMatch: false) }
    let header = "Views of pid \(pid) (\(ids.count) objects; capture session \(seconds) s; UIKit and screen alignment unverified). "
        + "Each line: class (address) x,y width×height in its superview, then hidden, alpha, id, label, text. "
        + "Lines with | are the view's active constraints (first item is the view; self is the view)."
    if lines.isEmpty { return header + "\n" + (wanted.isEmpty ? "No window." : "No view matches \"\(query)\".") }
    return header + "\n" + lines.joined(separator: "\n") + (lines.count >= maxLines ? "\n… more views: use query to narrow." : "")
}

// MARK: - Internal fixture-only editable protocol (schema 2)

private func jsonUUID(_ d: [String: Any], _ k: String) -> UUID? { (d[k] as? String).flatMap(UUID.init(uuidString:)) }
private func isJSONBool(_ v: Any?) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }

enum SimulatorViewEditableValue: Equatable {
    case hidden(Bool), alpha(Double)
    var property: String { if case .hidden = self { return "hidden" }; return "alpha" }
    var json: Any { switch self { case .hidden(let v): return v; case .alpha(let v): return v } }
    var isValid: Bool { if case .alpha(let n) = self { return n.isFinite && (0...1).contains(n) }; return true }
}
struct SimulatorViewEditingContext {
    let target: SimulatorViewCaptureTarget; let ownerID, inspectionID, targetEpoch, captureID: UUID; var validationOnly = false
}
extension SimulatorViewEditingContext {
    init(target: SimulatorViewCaptureTarget, result: SimulatorViewCaptureResult) throws {
        guard let o = jsonUUID(result.content, "ownerID"), let i = jsonUUID(result.content, "inspectionID"),
              let e = jsonUUID(result.content, "targetEpoch"), let c = jsonUUID(result.content, "captureID"),
              let v = result.content["validationOnly"] as? Bool, let ret = result.content["target"] as? [String: Any],
              NSDictionary(dictionary: ret).isEqual(to: target.json) else {
            throw ToolError("Editable result does not attest the requested target and generation.")
        }
        self.init(target: target, ownerID: o, inspectionID: i, targetEpoch: e, captureID: c, validationOnly: v)
    }
}
struct SimulatorViewEditIdentity { let editToken: UUID, expectedParentToken: UUID?, expectedWindowToken: UUID, expectedClass: String }
extension SimulatorViewEditIdentity {
    init(node: [String: Any]) throws {
        guard let token = jsonUUID(node, "editToken"), let win = jsonUUID(node, "windowToken"),
              let name = node["className"] as? String, !name.isEmpty, name.utf8.count <= 512 else {
            throw ToolError("Selected node has no editable identity.")
        }
        let parent: UUID?
        if node["parentID"] is NSNull { parent = nil }
        else if let v = jsonUUID(node, "parentID") { parent = v }
        else { throw ToolError("Selected node has invalid parent identity.") }
        self.init(editToken: token, expectedParentToken: parent, expectedWindowToken: win, expectedClass: name)
    }
}
struct SimulatorViewEditableCaptureRequest {
    var inspectionScope: [String: Any]? = nil; let target: SimulatorViewCaptureTarget
    var ownerID = UUID(), inspectionID = UUID(), operationID = UUID(), sequence: UInt64 = 1
    var replacing: SimulatorViewEditingContext? = nil, validationOnly = false
}
struct SimulatorViewEditRequest {
    let context: SimulatorViewEditingContext, identity: SimulatorViewEditIdentity
    let expected: SimulatorViewEditableValue, value: SimulatorViewEditableValue
    var operationID = UUID(); let sequence: UInt64
}
struct SimulatorViewRevertRequest {
    let context: SimulatorViewEditingContext, undoToken: UUID; var operationID = UUID(); let sequence: UInt64
}
enum SimulatorViewReleaseReason: String { case close, refresh, expired, cancel, targetChanged }
struct SimulatorViewReleaseRequest {
    let context: SimulatorViewEditingContext, reason: SimulatorViewReleaseReason; var operationID = UUID(); let sequence: UInt64
}
enum SimulatorViewMutationOutcome: String { case notEntered, appliedObserved, enteredUnverified, uncertain, notApplicable }

struct SimulatorViewMutationResult {
    let status: SimulatorViewCaptureStatus, operationID: UUID, mutationOutcome: SimulatorViewMutationOutcome
    let before, requested, observed: SimulatorViewEditableValue?, undoToken: UUID?
    let needsRefresh: Bool, cleanup: [String: Any], content: [String: Any]
    init(_ content: [String: Any], operationID: UUID) throws {
        let parsed = try SimulatorViewCaptureResult(content)
        guard let respID = jsonUUID(content, "operationID"), respID == operationID,
              let outcome = (content["mutationOutcome"] as? String).flatMap(SimulatorViewMutationOutcome.init(rawValue:)),
              let refresh = content["needsRefresh"] as? NSNumber, isJSONBool(refresh),
              let cleanup = content["cleanup"] as? [String: Any] else { throw ToolError("Invalid edit receipt identity or outcome.") }
        func typed(_ k: String) throws -> SimulatorViewEditableValue? {
            guard let raw = content[k], !(raw is NSNull) else { return nil }
            guard let n = raw as? NSNumber else { throw ToolError("Invalid typed edit receipt value.") }
            if isJSONBool(n) { return .hidden(n.boolValue) }
            guard n.doubleValue.isFinite, (0...1).contains(n.doubleValue) else { throw ToolError("Invalid alpha receipt.") }
            return .alpha(n.doubleValue)
        }
        status = parsed.status; self.operationID = respID; mutationOutcome = outcome
        before = try typed("before"); requested = try typed("requested"); observed = try typed("observed")
        if content["undoToken"] is String {
            guard let u = jsonUUID(content, "undoToken") else { throw ToolError("Invalid server undo token.") }
            undoToken = u
        } else { undoToken = nil }
        needsRefresh = refresh.boolValue; self.cleanup = cleanup; self.content = content
    }
}

private func simulatorViewEditableHelper(_ wire: [String: Any], cancellation: SimulatorViewCaptureCancellation) throws -> [String: Any] {
    guard !Thread.isMainThread else { throw ToolError("UIKit editing must run off the main thread.") }
    let folder = try simulatorViewCaptureFolder(), file = folder.appendingPathComponent("request.json")
    try writePrivateFile(file, contents: try JSONSerialization.data(withJSONObject: wire), error: "Cannot create private editable request.")
    do {
        var result = try simulatorViewCaptureHelper(arguments: ["--capture", file.path], cancellation: cancellation, folder: folder)
        result["evidenceDirectory"] = folder.path; return result
    } catch {
        return ["schemaVersion": 2, "status": "cleanupFailed", "operationID": wire["operationID"]!, "mutationOutcome": "uncertain",
                "setterEntered": false, "needsRefresh": true, "before": NSNull(), "requested": wire["value"] ?? NSNull(), "observed": NSNull(),
                "undoToken": NSNull(), "cleanup": ["verified": false], "message": String(describing: error), "evidenceDirectory": folder.path]
    }
}
private func simulatorViewMutation(_ ctx: SimulatorViewEditingContext, kind: String, opID: UUID, seq: UInt64,
                                   extra: [String: Any], cancellation: SimulatorViewCaptureCancellation) throws -> SimulatorViewMutationResult {
    var wire: [String: Any] = ["schemaVersion": 2, "kind": kind, "target": ctx.target.json, "validationOnly": ctx.validationOnly,
        "ownerID": ctx.ownerID.uuidString, "inspectionID": ctx.inspectionID.uuidString, "targetEpoch": ctx.targetEpoch.uuidString,
        "captureID": ctx.captureID.uuidString, "operationID": opID.uuidString, "sequence": seq]
    wire.merge(extra) { _, new in new }
    return try SimulatorViewMutationResult(simulatorViewEditableHelper(wire, cancellation: cancellation), operationID: opID)
}

func simulatorCaptureEditableViews(_ req: SimulatorViewEditableCaptureRequest,
                                   cancellation: SimulatorViewCaptureCancellation = .init()) throws -> SimulatorViewCaptureResult {
    if let old = req.replacing, !NSDictionary(dictionary: old.target.json).isEqual(to: req.target.json) {
        throw ToolError("Refresh target lifetime differs from the existing inspection.")
    }
    var wire: [String: Any] = ["schemaVersion": 2, "kind": "capture", "target": req.target.json,
        "validationOnly": req.replacing?.validationOnly ?? req.validationOnly,
        "ownerID": (req.replacing?.ownerID ?? req.ownerID).uuidString,
        "inspectionID": (req.replacing?.inspectionID ?? req.inspectionID).uuidString,
        "targetEpoch": req.replacing?.targetEpoch.uuidString as Any? ?? NSNull(),
        "replaceCaptureID": req.replacing?.captureID.uuidString as Any? ?? NSNull(),
        "operationID": req.operationID.uuidString, "sequence": req.sequence]
    if let scope = req.inspectionScope { wire["inspectionScope"] = scope }
    var result = try simulatorViewEditableHelper(wire, cancellation: cancellation)
    if result["status"] as? String == "success" {
        do { result["snapshot"] = try simulatorEditableViewHierarchySnapshot(result: result, target: req.target.json) }
        catch { result["status"] = "invalidResponse"; result["message"] = String(describing: error); result["needsRefresh"] = true }
    }
    return try SimulatorViewCaptureResult(result)
}
func simulatorEditView(_ req: SimulatorViewEditRequest,
                       cancellation: SimulatorViewCaptureCancellation = .init()) throws -> SimulatorViewMutationResult {
    guard req.expected.isValid, req.value.isValid, req.expected.property == req.value.property else {
        throw ToolError("Edit requires matching hidden Boolean or finite alpha values in 0...1.")
    }
    return try simulatorViewMutation(req.context, kind: "edit", opID: req.operationID, seq: req.sequence, extra: [
        "nodeToken": req.identity.editToken.uuidString, "expectedParentToken": req.identity.expectedParentToken?.uuidString as Any? ?? NSNull(),
        "expectedWindowToken": req.identity.expectedWindowToken.uuidString, "expectedClass": req.identity.expectedClass,
        "property": req.value.property, "expectedValue": req.expected.json, "value": req.value.json], cancellation: cancellation)
}
func simulatorRevertView(_ req: SimulatorViewRevertRequest,
                         cancellation: SimulatorViewCaptureCancellation = .init()) throws -> SimulatorViewMutationResult {
    try simulatorViewMutation(req.context, kind: "revert", opID: req.operationID, seq: req.sequence,
                              extra: ["undoToken": req.undoToken.uuidString], cancellation: cancellation)
}
func simulatorReleaseViews(_ req: SimulatorViewReleaseRequest,
                           cancellation: SimulatorViewCaptureCancellation = .init()) throws -> SimulatorViewMutationResult {
    try simulatorViewMutation(req.context, kind: "release", opID: req.operationID, seq: req.sequence,
                              extra: ["reason": req.reason.rawValue], cancellation: cancellation)
}

/// Called only by the explicit inspector button after verified session release.
func simulatorPrepareSwiftUIRecording(target: SimulatorViewCaptureTarget, scope: SimulatorAXScope,
                                      cancellation: SimulatorViewCaptureCancellation) throws -> [String: Any] {
    let folder = try simulatorViewCaptureFolder(), file = folder.appendingPathComponent("recording-request.json")
    let wire: [String: Any] = ["explicitClick": true, "target": target.json,
        "scope": ["deviceID": scope.deviceID, "bootIdentity": scope.deviceLifetime,
                  "presentation": scope.presentation, "generation": scope.generation, "runtime": scope.runtime]]
    guard FileManager.default.createFile(
        atPath: file.path, contents: try JSONSerialization.data(withJSONObject: wire),
        attributes: [.posixPermissions: 0o600]
    ) else { throw ToolError("Cannot create private recording preparation request.") }
    var result = try simulatorViewCaptureHelper(arguments: ["--prepare-recording", file.path], cancellation: cancellation, folder: folder)
    result["evidenceDirectory"] = folder.path
    return result
}
