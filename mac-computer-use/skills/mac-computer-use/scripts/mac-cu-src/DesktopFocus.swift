import AppKit
import ApplicationServices
import CryptoKit

private func focusedWindow(_ root: AXUIElement) -> AXUIElement? { element(attribute(root, kAXFocusedWindowAttribute)) }
private func descendsFrom(_ node: AXUIElement?, _ anc: AXUIElement) -> Bool { ancestor(node, limit: 32) { $0 == anc } != nil }
func belongsToWindow(_ c: AXUIElement, _ w: AXUIElement) -> Bool { ancestor(c, limit: maxDepth) { $0 == w || element(attribute($0, kAXWindowAttribute)) == w } != nil }
/// Runs `body` on the main thread, inline when already there (shutdown and menu quit run on main).
private func onMain<T>(_ body: () -> T) -> T { Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body) }
func hitElement(_ root: AXUIElement, at pt: CGPoint) -> AXUIElement? {
    var hit: AXUIElement?; return AXUIElementCopyElementAtPosition(root, Float(pt.x), Float(pt.y), &hit) == .success ? hit : nil
}

// MARK: - Foreground focus ownership

/// Pointer motion rule for the user-takeover tap of new foreground chains.
var desktopPointerTolerance: PointerTolerance = .standard

final class DesktopFocus {
    let owner: AgentSession, session: Session, id: String?, previous: NSRunningApplication?, previousWindow: AXUIElement?
    let originalPointer = CGEvent(source: nil)?.location, target: AXUIElement?, statusItem: AXUIElement?
    private(set) var popover: AXUIElement?, deadline: DispatchTime?
    private let lock = NSLock(), releaseLock = NSLock()
    /// Companion `foreground` scope, entered before the target is raised and ended after held inputs are released.
    private var companion = CompanionScopeToken.inert, companionOutcome = CompanionOutcome.none
    private var interruption: String?, workspaceObserver: NSObjectProtocol?, axObserver: AXObserver?, observedWindow: AXUIElement?
    /// Buttons and keys this chain pressed and has not released, guarded by `lock`. `inputsReleased` refuses later posts.
    private var held = HeldInputTracker(), inputsReleased = false, inputTap: InputEventTap?
    /// Whether the listen-only tap is watching for the user taking over (false without Input Monitoring).
    private(set) var inputTapActive = false

    init(owner: AgentSession, session: Session, begin: Bool, action: [String: Any]?) throws {
        self.owner = owner; self.session = session; id = begin ? UUID().uuidString : nil
        previous = frontmostPID().flatMap(NSRunningApplication.init(processIdentifier:))
        previousWindow = previous.flatMap { focusedWindow(AXUIElementCreateApplication($0.processIdentifier)) }
        let item = (action?["element"] as? Int).flatMap { session.elementByID[$0] }
        statusItem = item.flatMap { statusItems(of: session).contains($0) ? $0 : nil }; target = frontWindow(of: session)
        try axCheck(target != nil || statusItem != nil, "Cannot identify the foreground target window.")
    }
    var hasInterrupted: Bool { lock.withLock { interruption != nil } }
    private var interruptionReason: String? { lock.withLock { interruption } }
    private func invalidate(_ reason: String, outcome: CompanionOutcome = .none) {
        if lock.withLock({ guard interruption == nil else { return false }; interruption = reason; companionOutcome = outcome; return true }) {
            handleQueue.async { [weak self] in if let self, desktopHold === self { closeDesktopFocus(self, restore: false) } }
        }
    }
    func expectedWindow(_ w: AXUIElement?) -> Bool {
        if let target, let w, descendsFrom(w, target) || (axRole(w) == kAXSheetRole && children(target).contains(w)) { return true }
        if let statusItem, let w { return descendsFrom(w, statusItem) || children(statusItem).contains(w) }
        return w == nil && statusItem != nil
    }
    private func windowChanged(_ reported: AXUIElement) {
        let role = axRole(reported), appEvent = role == kAXApplicationRole, current = appEvent ? focusedWindow(session.root) : reported
        if !expectedWindow(current) { invalidate("The focus notification identified a different window (role \(role ?? "unavailable")).") }
        else if appEvent, current == observedWindow, statusItem == nil { invalidate("The app reported an ambiguous return to its previous window.") }
        observedWindow = current
    }
    func watch() throws {
        var installed = false
        onMain {
            observedWindow = focusedWindow(session.root)
            // The user's own key, click, scroll, drag, pointer move or Esc twice ends the chain without restoring focus.
            let tap = InputEventTap(tolerance: desktopPointerTolerance) { [weak self] decision in
                switch decision {
                case .killswitch(let reason): self?.invalidate(reason, outcome: .killswitch)
                case .userTakeover(let reason): self?.invalidate(reason, outcome: .takeover)
                case .ignore: break
                }
            }
            if tap.start() { inputTap = tap; inputTapActive = true } else { fputs("mac-cu: \(tap.failure ?? "The input tap is unavailable.")\n", stderr) }
            workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                if let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.processIdentifier != self.session.pid {
                    self.invalidate("Another app became active.")
                }
            }
            var obs: AXObserver?
            guard AXObserverCreate(session.pid, { _, node, _, ctx in
                if let ctx { Unmanaged<DesktopFocus>.fromOpaque(ctx).takeUnretainedValue().windowChanged(node) }
            }, &obs) == .success, let obs, AXObserverAddNotification(obs, session.root, kAXFocusedWindowChangedNotification as CFString, Unmanaged.passUnretained(self).toOpaque()) == .success else { return }
            axObserver = obs; CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes); installed = true
        }
        try axCheck(installed || (id == nil && statusItem != nil), "The app cannot report foreground window changes.")
    }
    func validate(point: CGPoint? = nil) throws {
        guard !hasInterrupted, !session.app.isTerminated, frontmostPID() == session.pid, expectedWindow(focusedWindow(session.root)) else {
            let reason = interruptionReason ?? "The target app or focused window changed."; invalidate(reason); throw ToolError("Foreground input stopped: " + reason, reason: .cancelled)
        }
        try axCheck(deadline.map { $0 > .now() } ?? true, "The foreground chain expired.")
        try axCheck(!owner.requestCancelled && modes()["input"] != "background", "Foreground input cancelled or disabled.", reason: .cancelled)
        if let point {
            let hit = hitElement(AXUIElementCreateSystemWide(), at: point)
            let win = hit.flatMap { element(attribute($0, kAXWindowAttribute)) ?? element(attribute($0, kAXTopLevelUIElementAttribute)) }
            try axCheck(hit != nil && win != nil && (expectedWindow(win) || statusItem.map { descendsFrom(hit, $0) } == true), "The pointer position does not belong to the owned window.")
        }
    }
    func post(_ event: CGEvent) throws {
        let key = event.type == .keyDown || event.type == .keyUp; try validate(point: key ? nil : event.location)
        if key, focusedWindow(session.root) == nil {
            let ok = statusItem.flatMap { statusPopover(in: [$0]) }.flatMap { p in element(attribute(session.root, kAXFocusedUIElementAttribute)).map { descendsFrom($0, p) } } == true
            try axCheck(ok, "Cannot verify the focused keyboard destination.")
        }
        tagMacCuEvent(event)
        try lock.withLock {
            if let reason = interruption { throw ToolError("Foreground input stopped: " + reason, reason: .cancelled) }
            try axCheck(!inputsReleased, "Foreground input already ended.")
            held.record(event, delivery: .hid); event.post(tap: .cghidEventTap)
        }
    }
    /// Releases held mouse buttons first, then keys in reverse press order, through the route that pressed them.
    private func releaseHeldInputs() {
        releaseLock.withLock {
            let plan = lock.withLock { inputsReleased = true; return held.drain() }
            guard !plan.isEmpty else { return }
            for (event, delivery) in HeldInputTracker.releaseEvents(for: plan, pointer: CGEvent(source: nil)?.location) {
                switch delivery { case .hid: event.post(tap: .cghidEventTap); case .pid(let pid): event.postToPid(pid) }
                usleep(2_000)
            }
        }
    }
    /// Daemon exit: release what is still pressed without waiting for handleQueue. The tap stops when on main.
    fileprivate func releaseForShutdown() {
        if Thread.isMainThread { inputTap?.stop(); inputTap = nil }
        releaseHeldInputs()
    }
    /// Publishes `foreground` with the target window frame. Called once, before the target is raised.
    func beginCompanion() {
        guard lock.withLock({ companion == .inert }) else { return }
        let token = CompanionBridge.shared.begin(.foreground, avoid: target.flatMap(frame).map { [$0] } ?? [])
        lock.withLock { companion = token }
    }
    private func endCompanion() {
        let (token, outcome) = lock.withLock { () -> (CompanionScopeToken, CompanionOutcome) in
            defer { companion = .inert }; return (companion, companionOutcome)
        }
        CompanionBridge.shared.end(token, outcome: outcome)
    }
    deinit { CompanionBridge.shared.end(companion) }
    func finish(restore: Bool) -> Bool {
        onMain {
            if let o = workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
            if let o = axObserver { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes) }
            inputTap?.stop()
            (workspaceObserver, axObserver, inputTap) = (nil, nil, nil)
        }
        releaseHeldInputs()
        endCompanion()
        guard restore, !hasInterrupted, frontmostPID() == session.pid, expectedWindow(focusedWindow(session.root)) else { return false }
        if let originalPointer { CGWarpMouseCursorPosition(originalPointer) }
        guard let previous, previous.processIdentifier != session.pid else { return true }
        let prevAX = AXUIElementCreateApplication(previous.processIdentifier)
        guard !previous.isTerminated, let previousWindow, focusedWindow(prevAX) == previousWindow else { return false }
        axSet(prevAX, kAXFrontmostAttribute, kCFBooleanTrue)
        for _ in 0..<10 {
            let now = frontmostPID()
            if now == previous.processIdentifier { return focusedWindow(prevAX) == previousWindow }
            if now != session.pid { break }; usleep(20_000)
        }
        return false
    }
    func retainPopover(_ el: AXUIElement) { guard popover == nil else { return }; popover = el; checkPopoverPresence() }
    private func checkPopoverPresence() {
        handleQueue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
            guard let self, desktopHold === self, let item = self.statusItem else { return }
            guard self.popover == statusPopover(in: [item]) else { return _ = closeDesktopFocus(self, restore: false) }
            if (try? self.validate()) != nil { self.checkPopoverPresence() } else { closeDesktopFocus(self) }
        }
    }
    func renew() {
        let expiry = DispatchTime.now() + .seconds(30); deadline = expiry
        handleQueue.asyncAfter(deadline: expiry) { [weak self] in if let self, desktopHold === self, self.deadline == expiry { closeDesktopFocus(self) } }
    }
}

private(set) var desktopHold: DesktopFocus?
var realDesktopInput: DesktopFocus?
/// The held focus as seen from shutdown paths that cannot wait for handleQueue (signals, menu quit, the quit command).
private let shutdownFocusLock = NSLock()
private var shutdownFocus: DesktopFocus?

/// Releases inputs the active foreground chain still holds before the daemon exits. Safe from any thread.
func releaseActiveDesktopFocusOnShutdown() { shutdownFocusLock.withLock { shutdownFocus }?.releaseForShutdown() }

@discardableResult func closeDesktopFocus(_ held: DesktopFocus, restore: Bool = true) -> Bool {
    guard desktopHold === held else { return false }; desktopHold = nil
    defer { shutdownFocusLock.withLock { if shutdownFocus === held { shutdownFocus = nil } } }
    if let id = held.id { held.owner.lastEndedDesktopChain = (id, held.session.app) }
    coordination.release(resource: .desktopFocus, sessionID: held.owner.activityID.uuidString)
    return held.finish(restore: restore)
}
func releaseDesktopFocus(owner: AgentSession) { if let h = desktopHold, h.owner === owner { closeDesktopFocus(h) } }
private func discardExpiredFocus() { if let h = desktopHold, h.hasInterrupted || h.session.app.isTerminated || h.deadline.map({ $0 <= .now() }) == true { closeDesktopFocus(h) } }
func desktopFocusBusy(owner: AgentSession) -> Bool { discardExpiredFocus(); return desktopHold != nil }

func guardDesktopAct(_ chain: String?, session: Session, owner: AgentSession) throws {
    discardExpiredFocus()
    guard let held = desktopHold else {
        try axCheck(chain == nil || chain == "begin", "Unknown or expired foreground chain. Inspect state before starting again."); return
    }
    if held.owner !== owner {
        let pidText = held.owner.identity.map { " (PID \($0.pid))" } ?? ""
        throw ToolError("Desktop focus is held by \(held.owner.approvalLabel)\(pidText) on \(held.session.name). Retry after they finish or increase wait.")
    }
    try axCheck(held.session === session, "Desktop focus is busy with \(held.session.name).")
    try axCheck(chain == held.id && (chain != nil || held.popover != nil), "Supply the active foreground chain ID.")
    do { try held.validate() } catch { closeDesktopFocus(held); throw error }
}

private func endDesktopChain(_ id: String, owner: AgentSession, app: String) throws -> [String: Any] {
    let target = app.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard let held = desktopHold, held.id == id, held.owner === owner else {
        try axCheck(owner.lastEndedDesktopChain.map { $0.id == id && matches($0.app, target) } == true, "Unknown foreground chain for this app.")
        return textResult("Foreground chain already ended.")
    }
    try axCheck(matches(held.session.app, target), "The foreground chain belongs to a different app.")
    return textResult(closeDesktopFocus(held) ? "Foreground chain ended." : "Foreground chain ended. Previous focus was not restored.")
}

func acquireDesktopFocus(session: Session, owner: AgentSession, chain: String?, action: [String: Any]?, admission: DesktopAttempt?) throws -> DesktopFocus {
    try guardDesktopAct(chain, session: session, owner: owner)
    if let held = desktopHold { return held }
    let held = try DesktopFocus(owner: owner, session: session, begin: chain == "begin", action: action)
    try axCheck(admission == nil || admission?.window == held.target, "The background attempt window changed. Inspect the current target before sending input.", reason: .targetChanged)
    desktopHold = held; shutdownFocusLock.withLock { shutdownFocus = held }
    _ = coordination.acquire(resource: .desktopFocus, holder: owner.coordinationHolder(tool: "act", purpose: session.name), waitSeconds: 0)
    held.beginCompanion()
    do {
        if frontmostPID() != session.pid { bringToFront(session, window: held.target) }
        try held.validate(); try held.watch(); try held.validate(); if held.id != nil { held.renew() }
    } catch { closeDesktopFocus(held); throw error }
    return held
}

// MARK: - Snapshot & background-attempt admission

private struct DesktopSnapshot { let owner: UUID, session: Session, window: AXUIElement?, revision: UUID, bounds: CGRect?, scale: CGFloat }
struct DesktopAttempt {
    fileprivate let token = UUID().uuidString, issued = ProcessInfo.processInfo.systemUptime
    fileprivate let owner: UUID, session: Session, window: AXUIElement?, controls: [AXUIElement], operation: SHA256.Digest
    fileprivate var observed = false
}

private var desktopSnapshots: [pid_t: DesktopSnapshot] = [:], desktopAttempts: [pid_t: DesktopAttempt] = [:]
private func usesCoordinates(_ action: [String: Any]) -> Bool { ["click_at", "drag"].contains(action.str("type") ?? "") }

private func desktopCheckSnapshot(_ client: AgentSession, _ session: Session, _ actions: [[String: Any]]) throws {
    guard actions.contains(where: { $0["element"] != nil || usesCoordinates($0) }) else { return }
    guard let snap = desktopSnapshots[session.pid], snap.owner == client.activityID, snap.session === session,
          !session.app.isTerminated, snap.window == frontWindow(of: session), snap.revision == session.stateRevision else {
        throw ToolError("The target snapshot changed. Call get_app_state and use its current targets.", reason: .staleTarget)
    }
    for action in actions where action["element"] != nil {
        try axCheck((action["element"] as? Int).map { session.elementByID[$0] != nil } == true, "An element number is outside the current snapshot. Call get_app_state before sending input.")
    }
    let badGeo = actions.contains(where: usesCoordinates) && (snap.bounds == nil || snap.scale != session.screenshotScale || snap.bounds != snap.window.flatMap(frame))
    if badGeo { throw ToolError("The target window geometry changed. Read its screenshot again before using coordinates.", reason: .staleTarget) }
}

private func desktopRecordSnapshot(_ client: AgentSession, _ session: Session, observed: Bool) {
    let window = session.stateWindow
    guard window == frontWindow(of: session) else { desktopSnapshots[session.pid] = nil; return }
    desktopSnapshots[session.pid] = DesktopSnapshot(owner: client.activityID, session: session, window: window,
        revision: session.stateRevision, bounds: session.stateBounds, scale: session.screenshotScale)
    if observed, let a = desktopAttempts[session.pid], a.owner == client.activityID, a.session === session, a.window == window {
        desktopAttempts[session.pid]?.observed = true
    }
}

private func hitControl(_ s: Session, _ b: CGRect, _ a: [String: Any], x: String, y: String) -> AXUIElement? {
    guard let px = a.dbl(x), let py = a.dbl(y), s.screenshotScale > 0 else { return nil }
    let pt = CGPoint(x: b.minX + px / s.screenshotScale, y: b.minY + py / s.screenshotScale)
    return b.contains(pt) ? hitElement(s.root, at: pt) : nil
}

private func desktopPrepareAttempt(_ client: AgentSession, _ session: Session, _ actions: [[String: Any]]) -> DesktopAttempt? {
    guard actions.count == 1, var action = actions.first, let kind = action.str("type"),
          !session.app.isTerminated, (try? desktopCheckSnapshot(client, session, actions)) != nil else { return nil }
    action["capture_id"] = nil // a retry may cite a newer picture of the same geometry
    let window = frontWindow(of: session), controls: [AXUIElement]
    switch kind {
    case "click", "set_value", "select_text", "scroll", "perform":
        guard let i = action.removeValue(forKey: "element") as? Int, let c = session.elementByID[i] else { return nil }
        guard flag(c, kAXEnabledAttribute) != false, statusItems(of: session).contains(c) || window.map({ belongsToWindow(c, $0) }) == true else { return nil }
        controls = [c]
    case "press_key", "type_text":
        guard let window, let f = element(attribute(session.root, kAXFocusedUIElementAttribute)), belongsToWindow(f, window) else { return nil }
        controls = [f]
    case "click_at", "drag":
        guard let window, let bounds = frame(window) else { return nil }
        let pairs = kind == "drag" ? [("x", "y"), ("to_x", "to_y")] : [("x", "y")]
        controls = pairs.compactMap { hitControl(session, bounds, action, x: $0.0, y: $0.1) }
        guard controls.count == pairs.count, controls.allSatisfy({ belongsToWindow($0, window) }) else { return nil }
    case "menu":
        guard window != nil, let path = action["path"] as? [String], !path.isEmpty, let item = try? resolveMenu(path, session: session) else { return nil }
        controls = [item]
    default: return nil
    }
    guard let data = try? JSONSerialization.data(withJSONObject: action, options: [.sortedKeys]) else { return nil }
    return DesktopAttempt(owner: client.activityID, session: session, window: window, controls: controls, operation: SHA256.hash(data: data))
}

func checkForegroundEvidence(readBack: Bool, expected: String?, observed: String?) throws {
    try axCheck(readBack, "No unfiltered observation of the same window after the background action.", reason: .foregroundReadback)
    let exp = expected?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let obs = observed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    try axCheck(!exp.isEmpty && !obs.isEmpty && exp != obs, "Expected and observed results are missing or identical.", reason: .foregroundExplanation)
}

private func desktopConsumeAttempt(_ client: AgentSession, _ session: Session, _ actions: [[String: Any]],
                                   receipt: String?, expected: String?, observed: String?) throws -> DesktopAttempt {
    guard let attempt = desktopAttempts[session.pid], attempt.owner == client.activityID, attempt.session === session,
          attempt.token == receipt, ProcessInfo.processInfo.systemUptime - attempt.issued < 30 else {
        throw ToolError("Auto mode needs a current background receipt for this operation.", reason: .receiptInvalid)
    }
    try checkForegroundEvidence(readBack: attempt.observed, expected: expected, observed: observed)
    let retry = desktopPrepareAttempt(client, session, actions)
    try axCheck(retry?.window == attempt.window && retry?.controls == attempt.controls && retry?.operation == attempt.operation,
                "The target or action differs from the background attempt. Read the window and reconcile its current state.", reason: .targetChanged)
    desktopAttempts[session.pid] = nil; return attempt
}

/// A `capture_id` on click_at/drag must be this client's picture of the current front window, from the latest read,
/// at the current bounds and scale, with every endpoint inside it. Omitting it keeps the previous behavior.
func desktopCheckCaptures(_ client: AgentSession, _ session: Session, _ actions: [[String: Any]]) throws {
    for action in actions where usesCoordinates(action) {
        guard let id = action.str("capture_id") else { continue }
        guard let rec = session.captures[client.activityID]?.first(where: { $0.id == id }) else {
            throw ToolError("Unknown capture_id for this client and app. Read the window with a screenshot again.", reason: .staleTarget)
        }
        let front = frontWindow(of: session)
        guard rec.revision == session.stateRevision, rec.window == front, rec.scale == session.screenshotScale, front.flatMap(frame) == rec.bounds else {
            throw ToolError("capture_id is stale: the window or its latest read changed since that screenshot. Take a new one.", reason: .staleTarget)
        }
        let pairs = action.str("type") == "drag" ? [("x", "y"), ("to_x", "to_y")] : [("x", "y")]
        try axCheck(pairs.allSatisfy { k in
            guard let x = action.dbl(k.0), let y = action.dbl(k.1) else { return false }
            return x >= 0 && y >= 0 && x < rec.bounds.width * rec.scale && y < rec.bounds.height * rec.scale
        }, "A coordinate is outside the picture of capture_id \(id).")
    }
}

func desktopForgetAttempts(_ client: AgentSession) {
    sessions.values.forEach { $0.captures[client.activityID] = nil }
    desktopAttempts = desktopAttempts.filter { $0.value.owner != client.activityID }
    desktopSnapshots = desktopSnapshots.filter { $0.value.owner != client.activityID }
}

// MARK: - Tool entry

func desktopTool(_ name: String, _ args: [String: Any], screenshot: Bool, guides: Bool) throws -> [String: Any] {
    let client = try axNeed(currentSession, "Desktop operations require a client connection.")
    let app = args.str("app") ?? "", chain = args.str("chain")
    if name == "act", args.bool("end") == true {
        try axCheck(chain != nil && chain != "begin" && !app.isEmpty && args["actions"] == nil, "End a chain with app, its chain ID and end:true. Omit actions.")
        return try endDesktopChain(chain!, owner: client, app: app)
    }
    let target = try session(for: app)
    if name == "get_app_state" {
        if let chain { try axCheck(chain != "begin", "Observation needs an existing chain ID."); try guardDesktopAct(chain, session: target, owner: client) }
        // A filtered read never moves this client's delta baseline and never counts as a foreground-retry readback.
        let query = args.str("query")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let observing = CompanionBridge.shared.begin(.observing); defer { CompanionBridge.shared.end(observing) }
        let content = try state(of: target, screenshot: screenshot, guides: guides, delta: false, commit: query.isEmpty, query: query)
        let captureID = target.issuedCaptureID
        desktopRecordSnapshot(client, target, observed: query.isEmpty)
        return captureID.map { ["content": content, "structuredContent": ["capture_id": $0]] } ?? ["content": content]
    }
    let actions = try axNeed(args.dicts("actions").flatMap { $0.isEmpty ? nil : $0 }, "act requires a nonempty actions array. To release a chain, use end:true.")
    try guardDesktopAct(chain, session: target, owner: client)
    try desktopCheckCaptures(client, target, actions)
    let mode = modes()["input"] ?? "auto", requested = args.bool("foreground") == true
    let beginning = chain == "begin", continuing = chain != nil && !beginning, popoverHeld = desktopHold?.popover != nil
    try axCheck(!(mode == "background" && (requested || chain != nil)), "The user selected background-only input. Foreground actions are disabled.")
    try axCheck(!(beginning && !requested && mode != "foreground"), "Start a foreground chain with foreground:true. Use ordinary background calls otherwise.")
    if chain != nil || popoverHeld || (requested && mode == "auto") { try desktopCheckSnapshot(client, target, actions) }
    let admission = mode == "auto" && requested && !continuing && !popoverHeld
        ? try desktopConsumeAttempt(client, target, actions, receipt: args.str("receipt"), expected: args.str("expected"), observed: args.str("observed")) : nil
    let attempt = mode == "auto" && !requested && chain == nil && !popoverHeld ? desktopPrepareAttempt(client, target, actions) : nil
    desktopAttempts[target.pid] = nil; desktopSnapshots[target.pid] = nil
    var result = try act(actions, session: target, foreground: requested, screenshot: screenshot, guides: guides,
                         goal: args.str("goal"), chain: chain, inputMode: mode, admission: admission,
                         fullTree: args.str("tree") == "full")
    if result.bool("isError") != true {
        if let attempt, !attempt.session.app.isTerminated, ProcessInfo.processInfo.systemUptime - attempt.issued < 30 {
            desktopAttempts[attempt.session.pid] = attempt
            result["structuredContent"] = (result.dict("structuredContent") ?? [:]).merging(["receipt": attempt.token]) { $1 }
            result["content"] = (result.dicts("content") ?? []) + [["type": "text", "text": "Background attempt receipt: " + attempt.token]]
        }
        desktopRecordSnapshot(client, target, observed: false)
    }
    return result
}
