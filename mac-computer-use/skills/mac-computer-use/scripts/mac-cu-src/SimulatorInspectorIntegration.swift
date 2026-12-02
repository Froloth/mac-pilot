import AppKit

/// Internal injection is used by isolated checks. No transport field can enable a validation route.
struct SimulatorInspectorBackend {
    var capture: (SimulatorViewEditableCaptureRequest, SimulatorViewCaptureCancellation) throws -> SimulatorViewCaptureResult = { try simulatorCaptureEditableViews($0, cancellation: $1) }
    var edit: (SimulatorViewEditRequest, SimulatorViewCaptureCancellation) throws -> SimulatorViewMutationResult = { try simulatorEditView($0, cancellation: $1) }
    var revert: (SimulatorViewRevertRequest, SimulatorViewCaptureCancellation) throws -> SimulatorViewMutationResult = { try simulatorRevertView($0, cancellation: $1) }
    var release: (SimulatorViewReleaseRequest, SimulatorViewCaptureCancellation) throws -> SimulatorViewMutationResult = { try simulatorReleaseViews($0, cancellation: $1) }
}

/// Main-thread owner of one inspector. Slow debugger work never occupies the LCD's HID queue.
final class SimulatorInspectorCoordinator {
    private struct Ticket { let id = UUID(), context: SimulatorInspectorContext, generation: UInt64, cancellation = SimulatorViewCaptureCancellation() }
    private struct Session { let context: SimulatorViewEditingContext, scope: SimulatorAXScope, identities: [UUID: SimulatorViewEditIdentity]; var sequence: UInt64 = 2 }
    private static let closedMessage = "LCD 창이 닫혔습니다."
    private static var queues: [String: DispatchQueue] = [:] // Main-thread access; survives close/reopen.
    private weak var owner: SimulatorWindow?
    private let backend: SimulatorInspectorBackend, work: DispatchQueue
    private var ownerID = UUID(), revision: UInt64 = 1, controller: SimulatorInspectorWindowController?, pending: Ticket?, session: Session?
    private var closing = false, custody = 0, cleanupUncertain = false, recording = false
    var hostWorkSettled: Bool { precondition(Thread.isMainThread); return custody == 0 && pending == nil }

    init(owner: SimulatorWindow, backend: SimulatorInspectorBackend = SimulatorInspectorBackend()) {
        precondition(Thread.isMainThread); self.owner = owner; self.backend = backend
        let q = Self.queues[owner.id] ?? DispatchQueue(label: "mac-cu.inspector.\(owner.id)", qos: .userInitiated, autoreleaseFrequency: .workItem)
        Self.queues[owner.id] = q; work = q
    }
    private func context() -> SimulatorInspectorContext? {
        owner.map { .init(deviceID: $0.id, displayID: $0.active?.id ?? "main", targetID: "", targetLabel: "현재 LCD 앱 · 캡처 전", presentationRevision: revision) }
    }
    private func boundContext(_ base: SimulatorInspectorContext, target: SimulatorViewCaptureTarget, label: String) -> SimulatorInspectorContext {
        .init(deviceID: base.deviceID, displayID: base.displayID, targetID: "\(target.pid):\(target.start):\(target.path)", targetLabel: "\(label) · PID \(target.pid)", presentationRevision: base.presentationRevision)
    }
    func open() {
        precondition(Thread.isMainThread); guard !closing, let ctx = context() else { return }
        if let controller, !controller.isClosed { controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil); return }
        ownerID = UUID()
        let cb = SimulatorInspectorCallbacks(
            capture: { [weak self] in self?.capture($0, generation: $1, completion: $2) }, cancel: { [weak self] in self?.cancel($0, generation: $1) },
            edit: { [weak self] in self?.edit($0, command: $1, completion: $2) }, revert: { [weak self] in self?.revert($0, envelope: $1, completion: $2) },
            release: { [weak self] _, id in self?.release(inspectionID: id, reason: .refresh) },
            restoreHostFocus: { [weak self] in
                guard let self else { return }; self.controller = nil
                guard !self.closing, let o = self.owner, o.window.isVisible, NSApp.isActive else { return }
                o.window.makeKeyAndOrderFront(nil); o.toolbox.focusInspection()
            },
            prepareRecording: { [weak self] in self?.prepareRecording($0, completion: $1) })
        controller = SimulatorInspectorWindowController(context: ctx, callbacks: cb)
        controller?.window?.center(); controller?.showWindow(nil); controller?.window?.makeKeyAndOrderFront(nil)
    }
    func invalidate(reason: String) {
        precondition(Thread.isMainThread)
        pending?.cancellation.cancel(); pending = nil; release(inspectionID: nil, reason: .targetChanged); revision &+= 1
        if let ctx = context() { controller?.updateContext(ctx) }; controller?.markStale(reason: reason)
    }
    func close() { precondition(Thread.isMainThread); closing = true; invalidate(reason: Self.closedMessage); controller?.close(); controller = nil }
    private func cancel(_ ctx: SimulatorInspectorContext, generation g: UInt64) {
        if let p = pending, p.context == ctx, p.generation == g { p.cancellation.cancel(); pending = nil }
    }
    private func current(_ t: Ticket) -> Bool {
        pending?.id == t.id && !closing && !t.cancellation.isCancelled && owner != nil && controller?.isClosed == false && t.context.presentationRevision == revision
    }
    private func clearPending(_ t: Ticket) { if pending?.id == t.id { pending = nil } }
    private func start(_ ctx: SimulatorInspectorContext, generation g: UInt64) throws -> Ticket {
        guard !closing, !recording, pending == nil, let owner, ctx.deviceID == owner.id, ctx.presentationRevision == revision else {
            throw ToolError("검사 대상이 바뀌었습니다. 새로 캡처하세요.")
        }
        let t = Ticket(context: ctx, generation: g); pending = t; return t
    }
    private func scopeMatches(_ scope: SimulatorAXScope?, deviceID: String) throws -> Bool { try SimulatorAXHostLifecycle.shared.current(deviceID: deviceID) == scope }
    private func verifyFresh(device: NSObject, scope: SimulatorAXScope, context: SimulatorInspectorContext, target: SimulatorViewCaptureTarget, failure: String) throws {
        try handleQueue.sync {
            let screen = try activeScreen(of: device)
            guard try SimulatorInspectionHost.prepare(device: device, screen: screen) == scope, (screen?.id ?? "main") == context.displayID,
                  try simulatorFrontPid(device) == target.pid,
                  NSDictionary(dictionary: try simulatorViewCaptureTarget(pid: target.pid, deviceID: context.deviceID).json).isEqual(to: target.json)
            else { throw ToolError(failure) }
        }
    }
    private func runOnWork<T>(_ body: @escaping () throws -> T, finish: @escaping (Result<T, Error>) -> Void) {
        custody += 1; work.async { [self] in let r = Result(catching: body); DispatchQueue.main.async { [self] in custody -= 1; finish(r) } }
    }
    private func resolveTarget(device: NSObject, pres: String, context: SimulatorInspectorContext, cancel: SimulatorViewCaptureCancellation) throws -> (SimulatorViewCaptureTarget, SimulatorAXScope, String) {
        guard !cancel.isCancelled else { throw ToolError("캡처가 취소되었습니다.") }
        let screen = try activeScreen(of: device), scope = try SimulatorInspectionHost.prepare(device: device, screen: screen)
        guard scope.presentation == pres, (screen?.id ?? "main") == context.displayID else { throw ToolError("현재 LCD와 기기 화면이 다릅니다. 화면을 확인하고 다시 캡처하세요.") }
        let pid = try simulatorFrontPid(device), target = try simulatorViewCaptureTarget(pid: pid, deviceID: context.deviceID)
        guard try simulatorFrontPid(device) == pid else { throw ToolError("전면 앱이 바뀌었습니다. 다시 캡처하세요.") }
        return (target, scope, processName(pid))
    }
    private func capture(_ ctx: SimulatorInspectorContext, generation g: UInt64, completion: @escaping (Result<SimulatorInspectorCapture, Error>) -> Void) {
        precondition(Thread.isMainThread)
        guard let owner else { completion(.failure(ToolError(Self.closedMessage))); return }
        let ticket: Ticket; do { ticket = try start(ctx, generation: g) } catch { completion(.failure(error)); return }
        let device = owner.device, pres = SimulatorInspectionHost.presentation(device: device, screen: owner.active)
        handleQueue.async { [self] in
            let targetRes = Result { try resolveTarget(device: device, pres: pres, context: ctx, cancel: ticket.cancellation) }
            DispatchQueue.main.async { [self] in
                guard current(ticket) else { return }
                do {
                    let (target, scope, name) = try targetRes.get()
                    var req = SimulatorViewEditableCaptureRequest(target: target); req.ownerID = ownerID
                    req.inspectionScope = ["deviceID": scope.deviceID, "bootIdentity": scope.deviceLifetime, "displayID": ctx.displayID,
                                           "presentation": scope.presentation, "generation": scope.generation, "runtime": scope.runtime]
                    let bound = boundContext(ctx, target: target, label: name)
                    runOnWork({ [self] in
                        guard !ticket.cancellation.isCancelled, try scopeMatches(scope, deviceID: ctx.deviceID) else { throw ToolError("캡처 전에 화면 또는 대상이 바뀌었습니다.") }
                        func fresh() throws { try verifyFresh(device: device, scope: scope, context: ctx, target: target, failure: "Inspection boot, presentation or target changed.") }
                        try fresh(); let result = try backend.capture(req, ticket.cancellation)
                        do { try fresh() } catch {
                            if let arrived = try? SimulatorViewEditingContext(target: target, result: result) {
                                _ = try? backend.release(.init(context: arrived, reason: .targetChanged, sequence: 2), SimulatorViewCaptureCancellation())
                            }
                            throw error
                        }
                        return result
                    }, finish: { [self] res in
                        var arrived: SimulatorViewEditingContext?, accepted = false
                        defer { if !accepted, let arrived { release(arrived, sequence: 2, reason: .cancel) } }
                        do {
                            let result = try res.get(); arrived = try? SimulatorViewEditingContext(target: target, result: result)
                            guard current(ticket), try scopeMatches(scope, deviceID: ctx.deviceID) else { return }
                            pending = nil
                            guard result.status == .success else { throw ToolError(result.content.str("message") ?? "뷰 캡처를 완료하지 못했습니다: \(result.status.rawValue)") }
                            let parsed = try SimulatorInspectorSnapshot.parse(result.content, context: bound)
                            if parsed.editing != nil {
                                guard let arrived, let snap = result.content.dict("snapshot") else { throw ToolError("편집 캡처의 대상 수명을 확인할 수 없습니다.") }
                                session = Session(context: arrived, scope: scope, identities: try Self.identities(snap))
                            }
                            accepted = true; completion(.success(.init(context: bound, payload: result.content)))
                        } catch { clearPending(ticket); if !ticket.cancellation.isCancelled { completion(.failure(error)) } }
                    })
                } catch { pending = nil; completion(.failure(error)) }
            }
        }
    }
    private func prepareRecording(_ ctx: SimulatorInspectorContext, completion: @escaping (Result<SimulatorInspectorContext, Error>) -> Void) {
        precondition(Thread.isMainThread)
        guard !recording, !closing, pending == nil, custody == 0, !cleanupUncertain, let owner, let s = session,
              ctx == controller?.model.context, ctx.presentationRevision == revision, ctx.deviceID == owner.id else {
            completion(.failure(ToolError("진행 중인 작업 또는 정리되지 않은 검사 권한이 있습니다. 재실행하지 않았습니다."))); return
        }
        let device = owner.device, ticket = Ticket(context: ctx, generation: controller?.model.generation ?? 0)
        pending = ticket; recording = true; var releaseVerified = false, outcomeUncertain = false
        runOnWork({ [self] () throws -> SimulatorInspectorContext in
            func fresh() throws {
                guard !ticket.cancellation.isCancelled else { throw ToolError("검사 대상이 바뀌었습니다.") }
                try verifyFresh(device: device, scope: s.scope, context: ctx, target: s.context.target, failure: "앱 수명, 부팅 또는 화면이 바뀌었습니다. 재실행하지 않았습니다.")
            }
            try fresh(); outcomeUncertain = true
            let rel = try backend.release(.init(context: s.context, reason: .close, sequence: s.sequence), SimulatorViewCaptureCancellation())
            guard rel.status == .success, rel.cleanup.str("detach") == "success", rel.cleanup.bool("childrenReaped") == true,
                  rel.cleanup.dict("recovery")?.bool("verified") == true, rel.content.bool("registryReleased") == true else {
                throw ToolError("검사 세션 정리를 확인하지 못했습니다. 재실행하지 않았습니다.")
            }
            releaseVerified = true; outcomeUncertain = false; try fresh(); outcomeUncertain = true
            let res = try simulatorPrepareSwiftUIRecording(target: s.context.target, scope: s.scope, cancellation: ticket.cancellation)
            if let stage = res.str("stage"), ["notDispatched", "terminated", "newLifetimeBound"].contains(stage) { outcomeUncertain = false }
            guard res.str("status") == "success", let tgt = res.dict("target"), let pid = tgt["pid"] as? Int32 else {
                throw ToolError("재실행 결과: \(res["stage"] ?? "unknown") · \(res["message"] ?? "결과 확인 필요") · \(res["evidenceDirectory"] ?? "")")
            }
            let bound = try simulatorViewCaptureTarget(pid: pid, deviceID: ctx.deviceID)
            guard NSDictionary(dictionary: bound.json).isEqual(to: tgt), try scopeMatches(s.scope, deviceID: ctx.deviceID) else {
                throw ToolError("새 실행의 수명 또는 화면을 확인하지 못했습니다. 자동 재시도하지 않습니다.")
            }
            return boundContext(ctx, target: bound, label: "새 실행")
        }, finish: { [self] res in
            recording = false; if releaseVerified { session = nil }; clearPending(ticket)
            if outcomeUncertain { cleanupUncertain = true }
            guard !closing else { return }
            completion(ticket.cancellation.isCancelled ? .failure(ToolError("검사 대상이 바뀌었습니다. 재실행 결과를 확인한 뒤 새로 캡처하세요.")) : res)
        })
    }
    private static func identities(_ snapshot: [String: Any]) throws -> [UUID: SimulatorViewEditIdentity] {
        var out: [UUID: SimulatorViewEditIdentity] = [:]
        func visit(_ nodes: [[String: Any]], depth: Int) throws {
            guard depth <= 512 else { throw ToolError("편집 계층의 깊이가 너무 큽니다.") }
            for node in nodes {
                let id = try SimulatorViewEditIdentity(node: node)
                guard out.count < 20_000, out.updateValue(id, forKey: id.editToken) == nil else { throw ToolError("편집 노드 식별자가 중복되었거나 한도를 초과했습니다.") }
                try visit(node.dicts("children") ?? [], depth: depth + 1)
            }
        }
        try visit(snapshot.dicts("roots") ?? [], depth: 0); return out
    }
    private func edit(_ ctx: SimulatorInspectorContext, command cmd: InspectorCommand, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        mutate(ctx, ids: (cmd.captureID, cmd.inspection.inspectionID, cmd.inspection.ownerID, cmd.inspection.targetEpoch), completion: completion) { s in
            guard let tok = UUID(uuidString: cmd.editToken), let id = s.identities[tok] else { throw ToolError("선택한 편집 노드가 없습니다.") }
            func conv(_ v: InspectorEditValue) -> SimulatorViewEditableValue { switch v { case .hidden(let b): .hidden(b); case .alpha(let a): .alpha(a) } }
            let req = SimulatorViewEditRequest(context: s.context, identity: id, expected: conv(cmd.expected), value: conv(cmd.requested), operationID: cmd.operationID, sequence: s.sequence)
            return { [backend] in try backend.edit(req, $0) }
        }
    }
    private func revert(_ ctx: SimulatorInspectorContext, envelope env: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let op = env.str("operationID").flatMap(UUID.init(uuidString:)), let undo = env.str("undoToken").flatMap(UUID.init(uuidString:)),
              let cap = env.str("captureID"), let insp = env.str("inspectionID"), let own = env.str("ownerID"), let ep = env.str("targetEpoch") else {
            completion(.failure(ToolError("복원 식별자가 잘못되었습니다."))); return
        }
        mutate(ctx, ids: (cap, insp, own, ep), completion: completion) { s in
            let req = SimulatorViewRevertRequest(context: s.context, undoToken: undo, operationID: op, sequence: s.sequence)
            return { [backend] in try backend.revert(req, $0) }
        }
    }
    private func mutate(_ ctx: SimulatorInspectorContext, ids: (String, String, String, String), completion: @escaping (Result<[String: Any], Error>) -> Void,
                        prepare: (Session) throws -> (SimulatorViewCaptureCancellation) throws -> SimulatorViewMutationResult) {
        do {
            guard var s = session, ctx == controller?.model.context, s.context.captureID.uuidString == ids.0, s.context.inspectionID.uuidString == ids.1,
                  s.context.ownerID.uuidString == ids.2, s.context.targetEpoch.uuidString == ids.3,
                  try scopeMatches(s.scope, deviceID: ctx.deviceID) else { throw ToolError("편집 권한이나 대상이 바뀌었습니다. 새로 캡처하세요.") }
            let body = try prepare(s); s.sequence &+= 1; session = s
            let ticket = try start(ctx, generation: controller?.model.generation ?? 0), scope = s.scope
            runOnWork({ [self] in
                guard !ticket.cancellation.isCancelled, try scopeMatches(scope, deviceID: ctx.deviceID) else { throw ToolError("실행 전에 편집 대상이 바뀌었습니다.") }
                return try body(ticket.cancellation).content
            }, finish: { [self] res in guard current(ticket) else { return }; pending = nil; completion(res) })
        } catch { completion(.failure(error)) }
    }
    private func release(inspectionID: String?, reason: SimulatorViewReleaseReason) {
        guard !recording, let s = session, inspectionID == nil || inspectionID == s.context.inspectionID.uuidString else { return }
        session = nil; release(s.context, sequence: s.sequence, reason: reason)
    }
    private func release(_ ctx: SimulatorViewEditingContext, sequence: UInt64, reason: SimulatorViewReleaseReason) {
        let req = SimulatorViewReleaseRequest(context: ctx, reason: reason, sequence: sequence)
        runOnWork({ [backend] in
            let r = try backend.release(req, SimulatorViewCaptureCancellation())
            guard r.status == .success || r.status == .expired else { throw ToolError("\(r.status.rawValue): \(r.content["message"] ?? "")") }
        }, finish: { [weak self] res in
            if case .failure(let err) = res {
                self?.cleanupUncertain = true
                self?.owner?.content.chrome.showFeedback("편집 권한은 해제했지만 앱 내부 정리는 확인하지 못했습니다. \(err.localizedDescription)")
            }
        })
    }
}
