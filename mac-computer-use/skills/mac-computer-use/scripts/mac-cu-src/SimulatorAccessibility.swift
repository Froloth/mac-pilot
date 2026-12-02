// The accessibility tree of a booted iOS Simulator, for describe, wait, and tap with target.
// Uses AccessibilityPlatformTranslation (AXPTranslator) and SimDevice's async accessibility bridge
// (same delegate contract as idb's FBSimulatorAccessibilityCommands, github.com/cameroncooke/idb).
import AppKit

struct SimulatorElement {
    let role, label, identifier, value: String, frame: CGRect, depth: Int, screen: CGSize
    var supportedActions: [String] = [], enabled: Bool?
    var inside: Bool { CGRect(origin: .zero, size: screen).insetBy(dx: -1, dy: -1).contains(frame) }
    var offScreen: Bool { !CGRect(origin: .zero, size: screen).intersects(frame) }
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    var names: [String] { [label, identifier, value].filter { !$0.isEmpty } }
    var inspectionData: [String: Any] {
        var d: [String: Any] = ["role": role, "label": label, "identifier": identifier, "value": value, "x": frame.origin.x, "y": frame.origin.y,
                                "width": frame.width, "height": frame.height, "depth": depth, "inside": inside, "offScreen": offScreen, "actions": supportedActions]
        if let enabled { d["enabled"] = enabled }; return d
    }
    var line: String {
        let vis = offScreen ? "[off screen]" : (!inside && screen != .zero ? "[partly off screen]" : nil)
        return [role, label.isEmpty ? nil : "\"\(label)\"", identifier.isEmpty ? nil : "id=\(identifier)", value.isEmpty ? nil : "value=\"\(value)\"",
                "at \(Int(center.x)),\(Int(center.y)) (\(Int(frame.width))×\(Int(frame.height)))", vis].compactMap { $0 }.joined(separator: " ")
    }
}

private enum SAXLiveMetric { case request, reply, dispatch }
#if SAX_LIVE_VALIDATION
private var saxLiveCounts: [SAXLiveMetric: Int] = [.request: 0, .reply: 0, .dispatch: 0]
#endif
private func liveEvidence(_ m: SAXLiveMetric) {
    #if SAX_LIVE_VALIDATION
    saxLiveCounts[m, default: 0] += 1
    #endif
}
private let axCompletionQueue = DispatchQueue(label: "mac-cu.simulator-ax.completion", autoreleaseFrequency: .workItem)

final class SimulatorAccessibilityBridge: NSObject {
    private let lock = NSLock(); private var devices: [String: (device: NSObject, budget: SimulatorAXBudget)] = [:]
    func register(_ device: NSObject, budget: SimulatorAXBudget) -> String {
        SimulatorAXExecutor.sync { let t = UUID().uuidString; lock.withLock { devices[t] = (device, budget) }; return t }
    }
    func update(_ token: String, budget: SimulatorAXBudget) { SimulatorAXExecutor.sync { lock.withLock { devices[token]?.budget = budget } } }
    func unregister(_ token: String) { SimulatorAXExecutor.sync { lock.withLock { devices.removeValue(forKey: token)?.budget.cancel() } } }
    #if SAX_INSPECTION_TESTING || SAX_LIVE_VALIDATION
    var registrationCount: Int { lock.withLock { devices.count } }
    #endif
    @objc(accessibilityTranslationDelegateBridgeCallbackWithToken:)
    func callback(_ token: NSString) -> (AnyObject) -> AnyObject? {
        { [weak self] request in
            guard let self else { return nil }
            return SimulatorAXExecutor.sync {
                guard let reg = self.lock.withLock({ self.devices[token as String] }), (try? reg.budget.check()) != nil else { return nil }
                let reply = SimulatorAXReply(); liveEvidence(.request)
                let sent = SimulatorAXAdapter.sendRequest(request, device: reg.device, queue: axCompletionQueue) { reply.finish($0 as AnyObject?) }
                guard sent.status == .SAXOK else {
                    #if SAX_LIVE_VALIDATION
                    fputs("SAX bridge status=\(sent.status.rawValue) diagnostic=\(sent.diagnostic)\n", stderr)
                    #endif
                    reg.budget.cancel(); reply.finish(nil); return nil
                }
                let ans = reply.wait(reg.budget); if ans == nil { reg.budget.cancel() } else { liveEvidence(.reply) }; return ans
            }
        }
    }
    @objc(accessibilityTranslationConvertPlatformFrameToSystem:withToken:) func convert(_ rect: CGRect, token: NSString) -> CGRect { rect }
    @objc(accessibilityTranslationRootParentWithToken:) func rootParent(_ token: NSString) -> AnyObject? { nil }
}

private var axBridge: SimulatorAccessibilityBridge?, axTranslator: NSObject?
private func ax<T>(_ r: SAXResult, _ msg: String? = nil) throws -> T {
    guard r.status == .SAXOK, let v = r.objectValue as? T else { throw ToolError(msg ?? "AX boundary: \(r.diagnostic) [\(r.status.rawValue)]") }
    return v
}
private func axOK(_ r: SAXResult, _ msg: String) throws { guard r.status == .SAXOK else { throw ToolError(msg) } }
private func translator() throws -> (NSObject, SimulatorAccessibilityBridge) {
    if let axTranslator, let axBridge { return (axTranslator, axBridge) }
    guard dlopen(SimulatorAXProductProfile.axpImage, RTLD_NOW) != nil else { throw ToolError("AccessibilityPlatformTranslation unavailable") }
    let shared: NSObject = try ax(SimulatorAXAdapter.sharedTranslator()), bridge = SimulatorAccessibilityBridge()
    if let proto = objc_getProtocol("AXPTranslationTokenDelegateHelper") { class_addProtocol(SimulatorAccessibilityBridge.self, proto) }
    try axOK(SimulatorAXAdapter.installBridgeDelegate(bridge, translator: shared), "AX delegate installation failed")
    axTranslator = shared; axBridge = bridge; return (shared, bridge)
}

func simulatorPidPath(_ pid: Int32) -> String? {
    var path = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &path, UInt32(path.count)) > 0 ? String(cString: path) : nil
}
private func isSpringBoard(_ pid: Int32) -> Bool { simulatorPidPath(pid)?.hasSuffix("/SpringBoard.app/SpringBoard") == true }
func processName(_ pid: Int32) -> String { simulatorPidPath(pid).map { ($0 as NSString).lastPathComponent } ?? "pid \(pid)" }
private func frontTranslation(_ tr: NSObject, token: String) throws -> NSObject {
    let t: NSObject = try ax(SimulatorAXAdapter.frontApplication(tr, display: 0, token: token))
    try axOK(SimulatorAXAdapter.setToken(token, translation: t), "AX token installation failed"); return t
}
private func frontPid(_ tr: NSObject, token: String, message: String = "AX front PID unavailable") throws -> Int32 {
    try (ax(SimulatorAXAdapter.pid(try frontTranslation(tr, token: token)), message) as NSNumber).int32Value
}
func simulatorFrontPid(_ device: NSObject) throws -> Int32 {
    try SimulatorAXExecutor.sync {
        let (tr, bridge) = try translator(), budget = SimulatorAXBudget(), tok = bridge.register(device, budget: budget)
        defer { bridge.unregister(tok) }
        let pid = try frontPid(tr, token: tok); try budget.check(); return pid
    }
}
func simulatorElements(_ device: NSObject, screen active: ActiveScreen?, maxElements: Int = 600,
                       budget: SimulatorAXBudget = SimulatorAXBudget(),
                       objects: (([SimulatorElement], [NSObject]) throws -> Void)? = nil) throws -> [SimulatorElement] {
    try simulatorElementRead(device, screen: active, maxElements: maxElements, budget: budget, objects: objects).rows
}
private func simulatorElementRead(_ device: NSObject, screen active: ActiveScreen?, maxElements: Int,
                                  budget: SimulatorAXBudget, objects: (([SimulatorElement], [NSObject]) throws -> Void)? = nil)
    throws -> (rows: [SimulatorElement], target: SimulatorAXLifetime) {
    try SimulatorAXExecutor.sync {
        let scope = SimulatorAXScope(deviceID: udid(of: device), deviceLifetime: String(describing: ObjectIdentifier(device)),
                                     presentation: String(describing: active), generation: 0, runtime: "legacy-established-read", qualifiedAXPDisplay: nil)
        let snap = try simulatorAXSnapshot(device, screen: active, scope: scope, currentScope: { scope }, budget: budget, maxNodes: maxElements)
        defer { simulatorAXInvalidate(snap.captureID) }
        let rows = snap.nodes.map(\.row)
        try SimulatorAXInspectionService.shared.withLegacyObjects(snap.captureID, budget: budget) { try objects?(rows, $0) }
        return (rows, snap.target)
    }
}

private func matchingIndices(_ els: [SimulatorElement], _ target: String, visibleOnly: Bool) -> [Int] {
    let wanted = target.trimmingCharacters(in: .whitespaces); guard !wanted.isEmpty else { return [] }
    let pool = visibleOnly ? els.indices.filter { els[$0].frame.width > 0 && els[$0].frame.height > 0 && !els[$0].offScreen } : Array(els.indices)
    let exact = pool.filter { els[$0].names.contains { $0.caseInsensitiveCompare(wanted) == .orderedSame } }
    return exact.isEmpty ? pool.filter { els[$0].names.contains { $0.range(of: wanted, options: .caseInsensitive) != nil } } : exact
}
private func dispatchPress(_ obj: NSObject, _ msg: String) throws {
    let r = SimulatorAXAdapter.dispatch(.press, element: obj, qualified: true)
    guard r.status == .SAXOK, r.mutationOutcome == .dispatched else { throw ToolError(msg) }
}

/// Use iOS's three-finger editing menu without moving the input's caret or selection.
func pasteThroughSimulatorEditMenu(_ device: NSObject, screen: ActiveScreen?, link: HIDLink) throws -> Bool {
    func selRange(_ o: NSObject) -> NSRange? { (SimulatorAXAdapter.read(.selectedTextRange, element: o, protection: .unknown).objectValue as? NSValue)?.rangeValue }
    var input: SimulatorElement?, selection: NSRange?, preserved = false
    _ = try simulatorElements(device, screen: screen) { els, objs in
        let inputs = els.indices.filter { ["TextField", "TextArea"].contains(els[$0].role) && !els[$0].offScreen }
        let focused = inputs.first { (SimulatorAXAdapter.read(.focused, element: objs[$0], protection: .unknown).objectValue as? NSNumber)?.boolValue == true }
        guard let i = focused ?? (inputs.count == 1 ? inputs.first : nil), let r = selRange(objs[i]),
              simulatorPasteSelectionIsValid(r, value: els[i].value) else { return }
        input = els[i]; selection = r
    }
    guard let input, let selection else { return false }
    let spread = min(30, input.frame.width / 4)
    let contacts = (-1...1).enumerated().map { ["id": $0.offset + 1, "x": input.center.x + Double($0.element) * spread, "y": input.center.y] as [String: Any] }
    let frames = ["down", "up"].enumerated().map { i, ph in ["time": Double(i) * 0.1, "touches": contacts.map { $0.merging(["phase": ph]) { _, n in n } }] as [String: Any] }
    _ = try runSimulatorGesture(arguments: ["frames": frames], device: device, screen: screen, cancelled: { currentSession?.requestCancelled ?? false })
    usleep(250_000)
    _ = try simulatorElements(device, screen: screen) { els, objs in
        if let i = els.indices.first(where: { els[$0].role == input.role && els[$0].value == input.value && input.frame.insetBy(dx: -20, dy: -20).contains(els[$0].center) }) {
            preserved = selRange(objs[i]) == selection
        }
    }
    guard preserved else { throw ToolError("입력란의 선택 범위가 바뀌어 붙여넣기를 중단했습니다. 입력란을 다시 선택하고 시도하세요.") }
    for _ in 0..<5 {
        if let item = try simulatorElements(device, screen: screen).first(where: { ["붙여넣기", "Paste"].contains($0.label) && !$0.offScreen }) {
            link.touch(item.center, phase: 0, screen: screen); usleep(50_000); link.touch(item.center, phase: 2, screen: screen); return true
        }
        usleep(100_000)
    }
    return false
}
func pressSimulatorElement(_ device: NSObject, screen: ActiveScreen?, target: String) throws -> SimulatorElement {
    var pressed: SimulatorElement?
    _ = try simulatorElements(device, screen: screen) { els, objs in
        guard let i = matchingIndices(els, target, visibleOnly: false).first else { throw ToolError("No element named \"\(target)\". Run describe to see the screen.") }
        try dispatchPress(objs[i], "AX press rejected or uncertain; do not retry automatically"); pressed = els[i]
    }
    return pressed!
}
func simulatorMatches(_ els: [SimulatorElement], _ target: String) -> [SimulatorElement] {
    let m = matchingIndices(els, target, visibleOnly: true).map { els[$0] }; return m.filter(\.inside) + m.filter { !$0.inside }
}
func describeSimulator(_ device: NSObject, screen: ActiveScreen?, query: String) throws -> String {
    try describeSimulator(device, screen: screen, query: query, owner: nil, full: true)
}

private struct SimulatorDescriptionKey: Hashable { let owner: UUID, deviceID: String }
private struct SimulatorDescription {
    let screen: String, target: SimulatorAXLifetime, lines: [String]

    func compact(since previous: SimulatorDescription, full: String) -> String {
        guard screen == previous.screen, target == previous.target else { return full }
        let old = previous.lines
        guard old != lines else { return "No AX change yet (tree:\"full\" for full tree; wait or describe again before repeating input)." }
        let diff = lines.difference(from: old)
        let removed = Set(diff.removals.map { if case let .remove(offset, _, _) = $0 { return offset }; return -1 })
        let added = Set(diff.insertions.map { if case let .insert(offset, _, _) = $0 { return offset }; return -1 })
        var oldIndex = 0, newIndex = 0, count = 0, changes = ["AX changes (row positions before→after; tree:\"full\" for full tree):"]
        while oldIndex < old.count || newIndex < lines.count {
            let oldStart = oldIndex, newStart = newIndex
            while removed.contains(oldIndex) { oldIndex += 1 }
            while added.contains(newIndex) { newIndex += 1 }
            let removals = oldIndex - oldStart, additions = newIndex - newStart
            let changed = max(removals, additions)
            if changed == 0 { oldIndex += 1; newIndex += 1; continue }
            count += changed
            guard count * 5 <= max(old.count, lines.count) * 2 else { return full }
            let paired = min(removals, additions)
            for offset in 0..<paired {
                let from = oldStart + offset, to = newStart + offset
                changes.append("~ [\(from + 1)→\(to + 1)] " + lines[to])
            }
            for i in (oldStart + paired)..<oldIndex { changes.append("- [\(i + 1)] " + old[i]) }
            for i in (newStart + paired)..<newIndex { changes.append("+ [\(i + 1)] " + lines[i]) }
        }
        let delta = changes.joined(separator: "\n")
        return delta.utf8.count < full.utf8.count ? delta : full
    }
}
private let simulatorDescriptionLock = NSLock()
private var simulatorDescriptions: [SimulatorDescriptionKey: SimulatorDescription] = [:]
private var simulatorDescriptionOrder: [SimulatorDescriptionKey] = []

func describeSimulator(_ device: NSObject, screen: ActiveScreen?, query: String, owner: UUID?, full: Bool) throws -> String {
    let read = try simulatorElementRead(device, screen: screen, maxElements: 600, budget: SimulatorAXBudget())
    let els = read.rows, id = udid(of: device), name = device.value(forKey: "name") ?? id
    if !query.isEmpty {
        let m = simulatorMatches(els, query)
        guard !m.isEmpty else { return "No element of \(name)'s front app is named \"\(query)\". Run describe without query to see all." }
        return "Elements of \(name) named \"\(query)\" (role, label, id, value, center x,y in points, size):\n" + m.map(\.line).joined(separator: "\n")
    }
    let lines = els.map { String(repeating: "  ", count: $0.depth) + $0.line }
    let fullText = "Front app of \(name) (role, label, id, value, center x,y in points, size). Tap a center with tap x/y, or tap with target set to a label or id.\n"
        + lines.joined(separator: "\n")
    guard let owner else { return fullText }
    let key = SimulatorDescriptionKey(owner: owner, deviceID: id)
    let description = SimulatorDescription(screen: String(describing: screen), target: read.target, lines: lines)
    return simulatorDescriptionLock.withLock {
        let previous = simulatorDescriptions.updateValue(description, forKey: key)
        simulatorDescriptionOrder.removeAll { $0 == key }
        simulatorDescriptionOrder.append(key)
        if simulatorDescriptionOrder.count > 32 { simulatorDescriptions.removeValue(forKey: simulatorDescriptionOrder.removeFirst()) }
        guard !full, let previous else { return fullText }
        return description.compact(since: previous, full: fullText)
    }
}
func waitForSimulatorElement(_ device: NSObject, screen: ActiveScreen?, target: String, seconds: Double) throws -> (SimulatorElement, [SimulatorElement]) {
    let budget = SimulatorAXBudget(seconds: seconds)
    while true {
        let m = simulatorMatches(try simulatorElements(device, screen: screen, budget: budget), target)
        if let first = m.first { return (first, m) }
        if budget.expired { throw ToolError("No element named \"\(target)\" appeared in \(Int(seconds.rounded())) seconds. Run describe to see the screen.") }
        usleep(400_000)
    }
}
func pressSimulatorInspectionElement(_ device: NSObject, screen: ActiveScreen?, selected: [String: Any], pid: Int) throws {
    guard Int(try simulatorFrontPid(device)) == pid else { throw ToolError("전면 앱이 바뀌었습니다. 새로 읽으세요.") }
    _ = try simulatorElements(device, screen: screen) { els, objs in
        let m = els.indices.filter { NSDictionary(dictionary: els[$0].inspectionData).isEqual(to: selected) }
        guard m.count == 1, let i = m.first, els[i].supportedActions.contains("AXPress"), els[i].enabled != false else {
            throw ToolError("선택한 요소가 바뀌었거나 AX 실행을 지원하지 않습니다. 새로 읽으세요.")
        }
        try dispatchPress(objs[i], "AX press rejected or uncertain; refresh before another action")
    }
}

func simulatorAXSnapshot(_ device: NSObject, screen active: ActiveScreen?, scope: SimulatorAXScope,
                         currentScope: @escaping () throws -> SimulatorAXScope,
                         budget: SimulatorAXBudget = SimulatorAXBudget(), maxNodes: Int = 600) throws -> SimulatorAXSnapshot {
    try SimulatorAXExecutor.sync {
        try SimulatorAXInspectionService.shared.capture(backend: try simulatorAXRealBackend(device, active: active, scope: scope, currentScope: currentScope, budget: budget), budget: budget, maxNodes: maxNodes)
    }
}
private func simulatorAXRealBackend(_ device: NSObject, active: ActiveScreen?, scope: SimulatorAXScope,
                                    currentScope: @escaping () throws -> SimulatorAXScope,
                                    budget: SimulatorAXBudget, qualification override: SimulatorAXQualification? = nil) throws -> SimulatorAXBackend {
    let (tr, bridge) = try translator(), tok = bridge.register(device, budget: budget)
    let qual: SimulatorAXQualification
    do { qual = try override ?? SimulatorAXNativeMetadata.qualification(runtime: scope.runtime, executable: SimulatorAXLifetime.current(try frontPid(tr, token: tok)).executable) }
    catch { bridge.unregister(tok); throw error }
    let enforce = override == nil && qual.semanticActions
    return SimulatorAXBackend(
        begin: { bridge.update(tok, budget: $0) },
        root: { try ax(SimulatorAXAdapter.platformElement(tr, translation: frontTranslation(tr, token: tok))) },
        current: {
            let pid = try frontPid(tr, token: tok, message: "AX front PID failed"), cur = try currentScope()
            guard cur == scope else { throw SimulatorAXFailure.targetChanged }
            let target = try SimulatorAXLifetime.current(pid)
            if enforce, !SimulatorAXNativeMetadata.qualification(runtime: cur.runtime, executable: target.executable).semanticActions {
                throw ToolError("AX native provenance changed or became unavailable")
            }
            return (target, cur)
        },
        read: { field, obj, prot in
            if enforce, !SimulatorAXNativeMetadata.isElement(obj) { throw ToolError("AX receiver image is not qualified") }
            try axOK(SimulatorAXAdapter.setToken(tok, translation: try ax(SimulatorAXAdapter.read(.translation, element: obj, protection: .unknown)) as NSObject), "AX token failure")
            return SimulatorAXAdapter.read(field, element: obj, protection: prot)
        },
        dispatch: { liveEvidence(.dispatch); return SimulatorAXAdapter.dispatch($0, element: $1, qualified: true) },
        settable: { SimulatorAXAdapter.valueSettable($0, protection: $1) },
        setValue: { liveEvidence(.dispatch); return SimulatorAXAdapter.setValue($0, element: $1, protection: $2, qualified: true) },
        custom: { liveEvidence(.dispatch); return SimulatorAXAdapter.invokeCustomAction($0, element: $1, qualified: true) },
        point: { pt in
            guard let d = scope.qualifiedAXPDisplay else { throw ToolError("AXP display mapping unsupported") }
            return try ax(SimulatorAXAdapter.platformElement(tr, translation: try ax(SimulatorAXAdapter.element(at: pt, translator: tr, display: d, token: tok)) as NSObject))
        },
        release: { bridge.unregister(tok) },
        normalize: { frame, depth, pid in
            let rootTurn = depth == 0 && active.map { ($0.guestRotation == "rot90" || $0.guestRotation == "rot270") && frame.size == $0.unrotated } == true
            return (isSpringBoard(pid) || rootTurn ? active : nil).map { $0.shown(frame) } ?? active?.presentingGuestFrame(frame) ?? frame
        },
        screen: active?.points ?? screenSize(of: device), qualification: qual)
}
func simulatorAXInvalidate(_ captureID: String) { SimulatorAXInspectionService.shared.invalidate(captureID) }
func simulatorAXPoint(captureID: String, point: CGPoint, budget: SimulatorAXBudget = SimulatorAXBudget()) throws -> [String: Any] {
    try SimulatorAXInspectionService.shared.point(captureID: captureID, point: point, budget: budget)
}
func simulatorAXAction(_ req: SimulatorAXActionRequest, budget: SimulatorAXBudget = SimulatorAXBudget()) throws -> SimulatorAXActionResult {
    do { return try SimulatorAXInspectionService.shared.action(req, budget: budget) }
    catch let f as SimulatorAXFailure {
        return SimulatorAXActionResult(state: f == .targetChanged ? "targetChanged" : (f == .staleCapture ? "staleCapture" : "expiredCapture"), delivery: "notEntered")
    }
}

#if SAX_LIVE_VALIDATION
func simulatorAXLiveIdentity(_ device: NSObject, scope: SimulatorAXScope, validate: @escaping () throws -> SimulatorAXScope, recreate: () throws -> Void) throws -> [String: Any] {
    try SimulatorAXExecutor.sync {
        let be = try simulatorAXRealBackend(device, active: nil, scope: scope, currentScope: validate, budget: SimulatorAXBudget(seconds: 30))
        defer { be.release() }
        func readObj(_ o: NSObject?, _ f: SAXField) throws -> NSObject? { try o.flatMap { try be.read(f, $0, .unknown).objectValue as? NSObject } }
        func walk() throws -> ([NSObject], [String: NSObject]) {
            _ = try be.current(); var list: [NSObject] = [], ids: [String: NSObject] = [:], seen = Set<ObjectIdentifier>()
            func visit(_ o: NSObject, _ d: Int) throws {
                guard d < 40, list.count < 300, seen.insert(ObjectIdentifier(o)).inserted else { return }
                list.append(o)
                if let id = try be.read(.identifier, o, .unknown).objectValue as? String, id.hasPrefix("fixture.") { ids[id] = o }
                for c in try be.read(.children, o, .unknown).objectValue as? [NSObject] ?? [] { try visit(c, d + 1) }
            }
            try visit(be.root(), 0); return (list, ids)
        }
        let (first, a) = try walk(), (second, b) = try walk()
        let rows: [[String: Any]] = try a.keys.sorted().map { id in
            let o = a[id]!, t1 = try readObj(o, .translation), t2 = try readObj(b[id], .translation)
            let v = try be.read(.value, o, id == "fixture.secure" ? .protected : .clear)
            return ["identifier": id, "wrapperClass": NSStringFromClass(type(of: o)), "sameWrapper": b[id] === o,
                    "occurrences": second.filter { $0 === o }.count, "sameTranslation": t1 != nil && t1 === t2,
                    "translationClass": t1.map { NSStringFromClass(type(of: $0)) } ?? "nil", "valueStatus": v.status.rawValue,
                    "valueClass": v.objectValue.map { NSStringFromClass(type(of: $0 as AnyObject)) } ?? "nil"]
        }
        let prior = a["fixture.recreated"], (l1, f1) = (try readObj(prior, .label), try readObj(prior, .frame))
        try recreate()
        let (third, c) = try walk(), next = c["fixture.recreated"], (l2, f2) = (try readObj(next, .label), try readObj(next, .frame))
        return ["sameRecreatedLabel": l1 != nil && l1 == l2, "sameRecreatedFrame": f1 != nil && f1 == f2,
                "firstCount": first.count, "secondCount": second.count, "rows": rows,
                "recreatedOldWrapperOccurrences": prior.map { old in third.filter { $0 === old }.count } ?? -1,
                "recreatedSameWrapper": prior != nil && prior === next,
                "semanticQualified": false, "reason": "Identity measurements alone do not establish a guest lifetime rule"]
    }
}
func simulatorAXLiveEvidence() -> [String: Int] {
    SimulatorAXExecutor.sync { ["requests": saxLiveCounts[.request, default: 0], "replies": saxLiveCounts[.reply, default: 0],
                                "dispatches": saxLiveCounts[.dispatch, default: 0], "registeredTokens": axBridge?.registrationCount ?? 0] }
}
#endif

/// Read-only native provenance. Missing, oversized or malformed metadata fails closed.
enum SimulatorAXNativeMetadata {
    private static func plist(_ path: String) -> [String: Any]? {
        guard let f = FileHandle(forReadingAtPath: path) else { return nil }; defer { try? f.close() }
        guard let d = try? f.read(upToCount: 65537), d.count <= 65536 else { return nil }
        return try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any]
    }
    private static func verifiedImage(_ cls: AnyClass?, expected: String) -> String? {
        guard let cls, let raw = class_getImageName(cls) else { return nil }
        let actual = SimulatorAXProductProfile.canonicalImage(String(cString: raw))
        return actual == SimulatorAXProductProfile.canonicalImage(expected) ? actual : nil
    }
    static func qualification(runtime: String, executable: String, metadata: () -> [String: String] = read) -> SimulatorAXQualification {
        SimulatorAXProductProfile.select(runtime: runtime, executable: executable, metadata: metadata())
    }
    static func isElement(_ obj: NSObject) -> Bool {
        let cls: AnyClass = type(of: obj)
        return String(cString: class_getName(cls)) == "AXPMacPlatformElement" && verifiedImage(cls, expected: SimulatorAXProductProfile.axpImage) != nil
    }
    static func read() -> [String: String] {
        #if !arch(arm64)
        return [:]
        #else
        var out: [String: String] = ["architecture": "arm64"], host = [CChar](repeating: 0, count: 256), n = 256
        if sysctlbyname("kern.osversion", &host, &n, nil, 0) == 0, (2...256).contains(n) { out["hostBuild"] = String(cString: host) }
        let p = Process(), pipe = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]; p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        do {
            try p.run(); let dl = DispatchTime.now() + .seconds(2)
            while p.isRunning && DispatchTime.now() < dl { Thread.sleep(forTimeInterval: 0.005) }
            guard !p.isRunning, p.terminationStatus == 0 else { if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }; return [:] }
            let d = pipe.fileHandleForReading.readData(ofLength: 4097)
            guard d.count <= 4096, let dev = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  dev.hasPrefix("/"), dev.hasSuffix("/Contents/Developer"),
                  let v = plist((dev as NSString).deletingLastPathComponent + "/version.plist") else { return [:] }
            out["xcodeVersion"] = v["CFBundleShortVersionString"] as? String; out["xcodeBuild"] = v["ProductBuildVersion"] as? String
        } catch { return [:] }
        for (pre, name, exp) in [("axp", "AXPTranslator", SimulatorAXProductProfile.axpImage), ("core", "SimDevice", SimulatorAXProductProfile.coreImage)] {
            guard let img = verifiedImage(NSClassFromString(name), expected: exp),
                  let b = plist((exp as NSString).deletingLastPathComponent + "/Resources/Info.plist"),
                  let ver = b["CFBundleVersion"] as? String, let id = b["CFBundleIdentifier"] as? String else { return [:] }
            out[pre + "Image"] = img; out[pre + "ID"] = id; out[pre + "Version"] = ver
        }
        guard ["AXPTranslationObject", "AXPMacPlatformElement"].allSatisfy({ verifiedImage(NSClassFromString($0), expected: SimulatorAXProductProfile.axpImage) != nil }) else { return [:] }
        out["receiverImages"] = "verified"; return out
        #endif
    }
}
