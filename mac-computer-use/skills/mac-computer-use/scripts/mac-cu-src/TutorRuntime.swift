// mac-tutor runtime: read-only AX tracking, the `tutor` MCP tool, wait/cancellation and overlay lifetime.
//
// Security boundary (docs/design/mac-tutor.md §3): this file never posts CGEvents, never sets AX attributes and never
// performs AX actions other than kAXRaiseAction on the target window. kAXValueAttribute is read in exactly one place,
// tutorGuardedValue, after the secure-role and credential-sheet checks; every other AX read goes through tutorAX,
// which refuses kAXValueAttribute.
import AppKit
import ApplicationServices

// MARK: - Read-only AX

private func tutorAX(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    guard name != kAXValueAttribute else { return nil }
    var r: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, name as CFString, &r) == .success ? r : nil
}
private func tutorString(_ el: AXUIElement, _ name: String) -> String? {
    guard let s = tutorAX(el, name) as? String else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : String(t.prefix(200))
}
private func tutorBool(_ el: AXUIElement, _ name: String) -> Bool? { (tutorAX(el, name) as? NSNumber)?.boolValue }
private func tutorElement(_ raw: CFTypeRef?) -> AXUIElement? {
    raw.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
}
private func tutorChildren(_ el: AXUIElement) -> [AXUIElement] { tutorAX(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
/// Top-left global coordinates, like get_app_state.
private func tutorFrame(_ el: AXUIElement) -> CGRect? {
    var o = CGPoint.zero, sz = CGSize.zero
    guard let p = tutorAX(el, kAXPositionAttribute), let s = tutorAX(el, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: o, size: sz)
}
private let tutorCredentialProbe = CredentialProbe<AXUIElement>(
    role: { tutorString($0, kAXRoleAttribute) }, subrole: { tutorString($0, kAXSubroleAttribute) },
    identifier: { tutorString($0, kAXIdentifierAttribute) }, children: tutorChildren,
    parent: { tutorElement(tutorAX($0, kAXParentAttribute)) })

/// The only kAXValueAttribute read in tutor. Secure text roles and credential-sheet members are refused before the AX call.
func tutorGuardedValue(_ el: AXUIElement, role: String?, subrole: String?, inCredentialSheet: Bool) -> TutorSanitizedValue {
    guard !isSecureTextRole(role: role, subrole: subrole), !inCredentialSheet else {
        return sanitizeTutorObservation(role: role, subrole: subrole, inCredentialSheet: inCredentialSheet, rawValue: nil)
    }
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &raw) == .success, let raw else {
        return sanitizeTutorObservation(role: role, subrole: subrole, inCredentialSheet: false, rawValue: nil)
    }
    let scalar = CFGetTypeID(raw) == CFNumberGetTypeID() || CFGetTypeID(raw) == CFBooleanGetTypeID()
    let text = raw as? String ?? (scalar ? "\(raw)" : nil)
    return sanitizeTutorObservation(role: role, subrole: subrole, inCredentialSheet: false, rawValue: text)
}

/// Brings the target forward: kAXRaiseAction on the window (the single AX action tutor performs) and app activation.
private func tutorBringFront(_ app: NSRunningApplication, window: AXUIElement?) {
    if let window { _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
    DispatchQueue.main.async {
        app.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier,
                  let url = app.bundleURL else { return }
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
        }
    }
}

struct TutorWindowInfo { let element: AXUIElement; let frame: CGRect; let title: String?; let minimized: Bool }
struct TutorTargetMatch { let element: AXUIElement?; let frame: CGRect }

/// Running app by name or bundle ID (AppMatching rules); launches an installed app that is not running.
func tutorResolveApp(_ name: String) throws -> NSRunningApplication {
    let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !wanted.isEmpty else { throw ToolError("start needs app (name or bundle ID).") }
    let apps = DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }.filter { [.regular, .accessory].contains($0.activationPolicy) }
    switch matchApp(apps.map(identity), wanted: wanted) {
    case .one(let i): return apps[i]
    case .ambiguous(let ids):
        throw ToolError("Multiple running apps match \(name). Use the bundle ID: \(ids.compactMap { apps[$0].bundleIdentifier }.sorted().joined(separator: ", ")).")
    case .none:
        guard let url = applicationURL(wanted) else { throw ToolError("No app named \"\(name)\" is running or installed.") }
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        var launched: NSRunningApplication?; let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, _ in launched = app; done.signal() }
        _ = done.wait(timeout: .now() + 15)
        guard let launched else { throw ToolError("Could not open \(url.lastPathComponent).") }
        return launched
    }
}

/// The window to guide in: title substring `hint` first, otherwise focused, main, then first window.
func tutorForegroundWindow(pid: pid_t, hint: String?) -> TutorWindowInfo? {
    let root = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(root, 1)
    let windows = (tutorAX(root, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter { tutorFrame($0) != nil }
    let pick: AXUIElement?
    if let hint, !hint.isEmpty {
        pick = windows.first { tutorString($0, kAXTitleAttribute)?.range(of: hint, options: .caseInsensitive) != nil }
    } else {
        pick = [kAXFocusedWindowAttribute, kAXMainWindowAttribute].lazy.compactMap { tutorElement(tutorAX(root, $0)) }.first ?? windows.first
    }
    guard let w = pick, let f = tutorFrame(w) else { return nil }
    return TutorWindowInfo(element: w, frame: f, title: tutorString(w, kAXTitleAttribute), minimized: tutorBool(w, kAXMinimizedAttribute) ?? false)
}

/// Finds the control a spec names inside `window` (breadth-first, read-only). Exact identifier beats a case-insensitive
/// identifier, exact title/description/help beats a substring; `role` filters. `rect` is the window-relative fallback.
func tutorFindTarget(in window: TutorWindowInfo, spec: TutorTargetSpec, pinned: AXUIElement?) -> TutorTargetMatch? {
    if spec.highlightsWindow { return TutorTargetMatch(element: window.element, frame: window.frame) }
    if let pinned, let f = tutorFrame(pinned), f.width > 0, f.height > 0 { return TutorTargetMatch(element: pinned, frame: f) }
    if spec.identifier != nil || spec.title != nil || spec.role != nil {
        var queue = tutorChildren(window.element), seen = 0
        var best: (score: Int, element: AXUIElement)?
        let normRole = { (r: String) -> String in let l = r.lowercased(); return l.hasPrefix("ax") ? l : "ax" + l }
        let wantRole = spec.role.map(normRole), wantTitle = spec.title?.lowercased()
        while seen < queue.count, seen < 2500 {
            let node = queue[seen]; seen += 1
            var score = 0
            if wantRole == nil || tutorString(node, kAXRoleAttribute).map(normRole) == wantRole {
                if let want = spec.identifier, let id = tutorString(node, kAXIdentifierAttribute) {
                    score = id == want ? 40 : id.lowercased() == want.lowercased() ? 30 : 0
                }
                if let wantTitle {
                    let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap { tutorString(node, $0)?.lowercased() }
                    if labels.contains(wantTitle) { score = max(score, 20) } else if labels.contains(where: { $0.contains(wantTitle) }) { score = max(score, 10) }
                }
                if spec.identifier == nil, wantTitle == nil { score = 1 }
            }
            if score > (best?.score ?? 0) { best = (score, node); if score >= 40 { break } }
            queue += tutorChildren(node)
        }
        if let best, let f = tutorFrame(best.element), f.width > 0, f.height > 0 { return TutorTargetMatch(element: best.element, frame: f) }
    }
    if let rect = spec.rect { return TutorTargetMatch(element: nil, frame: rect.absolute(inTopLeftWindow: window.frame)) }
    return nil
}

/// Reads what an expectation needs without ever reading a secure or credential-sheet value.
func tutorProbeExpectation(window: TutorWindowInfo?, match: TutorTargetMatch?) -> TutorObservation {
    var o = TutorObservation()
    o.windowFound = window != nil && window?.minimized != true
    o.windowTitle = window?.title
    guard let match else {
        let children = window.map { tutorChildren($0.element).count } ?? -1
        o.fingerprint = "window|\(o.windowTitle ?? "")|\(children)"
        return o
    }
    o.targetFound = true
    guard let el = match.element, window.map({ !CFEqual(el, $0.element) }) ?? true else {
        o.fingerprint = "window|\(o.windowTitle ?? "")|\(window.map { tutorChildren($0.element).count } ?? -1)"
        return o
    }
    o.role = tutorString(el, kAXRoleAttribute); o.subrole = tutorString(el, kAXSubroleAttribute)
    let inSheet = credentialSheet(containing: el, tutorCredentialProbe) != nil
    let sanitized = tutorGuardedValue(el, role: o.role, subrole: o.subrole, inCredentialSheet: inSheet)
    o.value = sanitized.value; o.redacted = sanitized.redacted
    if let v = o.value, ["0", "1"].contains(v) { o.checked = v == "1" }
    let rel = window.map { CGRect(x: match.frame.minX - $0.frame.minX, y: match.frame.minY - $0.frame.minY, width: match.frame.width, height: match.frame.height) } ?? match.frame
    let flags = [kAXSelectedAttribute, kAXEnabledAttribute, kAXExpandedAttribute, kAXFocusedAttribute].map { tutorBool(el, $0).map { $0 ? "1" : "0" } ?? "-" }.joined()
    o.fingerprint = [o.role ?? "", tutorString(el, kAXTitleAttribute) ?? "", o.redacted ? "[redacted]" : (o.value ?? ""), flags,
                     "\(Int(rel.minX.rounded())),\(Int(rel.minY.rounded())),\(Int(rel.width.rounded())),\(Int(rel.height.rounded()))"].joined(separator: "|")
    return o
}

// MARK: - Runtime

final class TutorRuntime {
    static let shared = TutorRuntime()

    // Guarded by `cond`.
    private let cond = NSCondition()
    private var engine: TutorEngine?
    private weak var owner: AgentSession?
    private var ownerSessionID: String?
    private var persist = false
    private var app: NSRunningApplication?
    private var windowHint: String?
    private var pinned: [String: AXUIElement] = [:]
    private var windowFrame: CGRect?, targetFrame: CGRect?, windowTitle: String?, appFrontmost = true
    private var closeScheduled = false

    private let queue = DispatchQueue(label: "mac-cu.tutor")
    // Confined to `queue`: matched elements per step/spec, and polls to skip before searching a missing target again.
    private var matchCache: [String: AXUIElement] = [:], searchBackoff: [String: Int] = [:], cacheSession = ""
    private var timer: DispatchSourceTimer?
    // Main thread only.
    private var pane: TutorPaneWindow?, spotlight: TutorSpotlightWindow?, observer: NSObjectProtocol?, userOrigin: CGPoint?

    /// Menu bar line while a walkthrough is active: `튜터 · <app> · <step>/<total>`.
    var menuStatus: String? {
        cond.withLock { engine.flatMap { $0.isActive ? "튜터 · \($0.state.app) · \($0.state.current + 1)/\($0.state.steps.count)" : nil } }
    }

    // MARK: Tool

    func tool(_ args: [String: Any], session: AgentSession?, isCancelled: @escaping () -> Bool) throws -> [String: Any] {
        let action = args.str("action") ?? ""
        do {
            switch action {
            case "start": return try start(args, session: session)
            case "status": return try result()
            case "wait": return try wait(args, isCancelled: isCancelled)
            case "next": try mutate { try $0.advance(by: .agent) }
            case "prev": try mutate { try $0.back(by: .agent) }
            case "goto":
                guard let step = args.int("step") else { throw ToolError("goto needs step (1-based).") }
                try mutate { try $0.goto(step: step, by: .agent) }
            case "update":
                let patch = args.dict("step_patch") ?? [:]
                guard !patch.isEmpty || args.str("title") != nil else { throw ToolError("update needs step_patch or title.") }
                try mutate { e in
                    var edited = e
                    try edited.update(step: args.int("step"), patch: patch, title: args.str("title"))
                    if let app { pinned = try pins(for: edited, app: app) }
                    e = edited
                }
            case "focus": try focus()
            case "stop": stop(event: "agent_stop")
            default: throw ToolError("tutor action must be start, update, status, wait, next, prev, goto, focus or stop.")
            }
            if action != "stop" { refresh() }
            return try result()
        } catch let e as TutorInputError { throw ToolError(e.message) }
    }

    private func result(extra: [String: Any] = [:]) throws -> [String: Any] {
        let (snap, text) = try cond.withLock { () throws -> ([String: Any], String) in
            guard let e = engine else { throw ToolError("No tutor session. Start one with action start.") }
            var x = extra
            if let t = targetFrame { x["targetFrame"] = ["x": Int(t.minX), "y": Int(t.minY), "width": Int(t.width), "height": Int(t.height)] }
            return (e.snapshot(extra: x), e.summary)
        }
        var r = textResult(text); r["structuredContent"] = snap; return r
    }

    private func start(_ args: [String: Any], session: AgentSession?) throws -> [String: Any] {
        guard let name = args.str("app") else { throw ToolError("start needs app (name or bundle ID).") }
        guard let steps = args.dicts("steps") else { throw ToolError("start needs steps: [{title, target?, expect?, ...}].") }
        // Validate before touching the desktop.
        _ = try TutorEngine.start(title: args.str("title"), app: name, bundleID: nil, steps: steps)
        try cond.withLock {
            if let e = engine, e.isActive, let o = owner, o !== session {
                let pidText = o.identity.map { " (PID \($0.pid))" } ?? ""
                throw ToolError("Another agent session (\(o.approvalLabel)\(pidText)) is running a tutor walkthrough. Stop it first (tutor stop from that session or the menu bar), or pass wait.")
            }
        }
        let target = try tutorResolveApp(name)
        let appName = target.localizedName ?? name
        let engine = try TutorEngine.start(title: args.str("title"), app: appName, bundleID: target.bundleIdentifier, steps: steps)
        let pins = try pins(for: engine, app: target)
        stop(event: "agent_stop", closeUI: false)
        cond.withLock {
            self.engine = engine; self.owner = session; self.ownerSessionID = session?.activityID.uuidString; self.persist = args.bool("persist") ?? false
            self.app = target; self.windowHint = args.str("window"); self.pinned = pins
            (windowFrame, targetFrame, windowTitle, appFrontmost, closeScheduled) = (nil, nil, nil, true, false)
        }
        if let session {
            _ = coordination.acquire(resource: .tutor, holder: session.coordinationHolder(tool: "tutor", purpose: appName), waitSeconds: 0)
        }
        DispatchQueue.main.async { self.userOrigin = nil }
        let window = tutorForegroundWindow(pid: target.processIdentifier, hint: args.str("window"))
        tutorBringFront(target, window: window?.element)
        queue.sync { tick() }
        startPolling()
        return try result()
    }

    /// Element numbers from a get_app_state read of a non-protected app, resolved once per start/update (handleQueue).
    private func pins(for e: TutorEngine, app: NSRunningApplication) throws -> [String: AXUIElement] {
        let numbered = sessions[resolvedPid(app)]
        var map: [String: AXUIElement] = [:]
        for step in e.state.steps {
            for (key, spec) in [(step.id, step.target), (step.id + "#expect", step.expect?.target)] {
                guard let n = spec?.element else { continue }
                if let el = numbered?.elementByID[n] { map[key] = el; continue }
                if spec?.identifier == nil, spec?.title == nil, spec?.role == nil, spec?.rect == nil {
                    throw ToolError("Element \(n) is not from a current get_app_state read of \(e.state.app). Use identifier, title, role or rect.")
                }
            }
        }
        return map
    }

    private func mutate(_ change: (inout TutorEngine) throws -> Void) throws {
        try cond.withLock {
            guard var e = engine else { throw ToolError("No tutor session. Start one with action start.") }
            let before = e.state.revision
            try change(&e); engine = e
            if e.state.revision != before { cond.broadcast() }
        }
        afterTransition()
    }

    private func wait(_ args: [String: Any], isCancelled: () -> Bool) throws -> [String: Any] {
        let timeout = min(max(args.dbl("timeout") ?? 30, 1), 120)
        let deadline = Date().addingTimeInterval(timeout)
        let timedOut = try cond.withLock { () throws -> Bool in
            guard let first = engine else { throw ToolError("No tutor session. Start one with action start.") }
            let since = args.int("since_revision") ?? first.state.revision, id = first.state.id
            while let e = engine, e.state.id == id, e.isActive, e.state.revision <= since {
                if isCancelled() { throw ToolError("Tutor wait cancelled.", reason: .cancelled) }
                if Date() >= deadline { return true }
                cond.wait(until: min(deadline, Date().addingTimeInterval(0.25)))
            }
            return false
        }
        return try result(extra: ["timedOut": timedOut])
    }

    private func focus() throws {
        let (app, hint) = try cond.withLock { () throws -> (NSRunningApplication, String?) in
            guard let app, engine?.isActive == true else { throw ToolError("No active tutor session.") }
            return (app, windowHint)
        }
        tutorBringFront(app, window: tutorForegroundWindow(pid: app.processIdentifier, hint: hint)?.element)
        DispatchQueue.main.async { self.spotlight?.pulse() }
    }

    func bringFront() { try? focus() }

    // MARK: Lifetime

    /// Cancels the session (waking `wait`) and closes the pane and spotlight. Idempotent.
    func stop(event: String, closeUI: Bool = true) {
        let holderID = cond.withLock { () -> String? in
            if var e = engine, e.cancel(event: event) { engine = e; cond.broadcast() }
            let id = ownerSessionID; ownerSessionID = nil; return id
        }
        if let holderID { coordination.release(resource: .tutor, sessionID: holderID) }
        stopPolling()
        if closeUI { onMain { self.closeWindows() } }
    }
    /// Client disconnect: close a walkthrough this session started unless it asked to persist.
    func stopIfOwned(by session: AgentSession) {
        let owned = cond.withLock { engine?.isActive == true && owner === session && !persist }
        if owned { stop(event: "agent_stop") }
    }
    func isOwned(by session: AgentSession) -> Bool {
        cond.withLock { engine?.isActive == true && owner === session }
    }
    /// Daemon quit: always close.
    func stopAll() { stop(event: "agent_stop") }

    private func onMain(_ work: @escaping () -> Void) { Thread.isMainThread ? work() : DispatchQueue.main.async(execute: work) }

    private func afterTransition() {
        let (status, holderID) = cond.withLock { () -> (TutorSessionStatus?, String?) in
            let st = engine?.state.status
            if st == .cancelled || st == .completed {
                let id = ownerSessionID; ownerSessionID = nil; return (st, id)
            }
            return (st, nil)
        }
        if let holderID { coordination.release(resource: .tutor, sessionID: holderID) }
        switch status {
        case .cancelled?: stopPolling(); onMain { self.closeWindows() }
        case .completed?:
            stopPolling(); render()
            let shouldClose = cond.withLock { () -> Bool in defer { closeScheduled = true }; return !closeScheduled }
            if shouldClose {
                let id = cond.withLock { engine?.state.id }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if self.cond.withLock({ self.engine?.state.id == id && self.engine?.isActive == false }) { self.closeWindows() }
                }
            }
        default: render()
        }
    }

    private func startPolling() {
        stopPolling()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.35, repeating: 0.35, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        cond.withLock { timer = t }
        t.resume()
        DispatchQueue.main.async {
            guard self.observer == nil else { return }
            self.observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
                self.refresh()
            }
        }
    }
    private func stopPolling() {
        let t = cond.withLock { () -> DispatchSourceTimer? in defer { timer = nil }; return timer }
        t?.cancel()
    }
    /// Immediate re-probe (다시 확인, app activation, agent transitions).
    func refresh() { queue.async { self.tick() } }
    /// 다시 확인: forget cached matches and search again now.
    private func recheck() { queue.async { self.matchCache = [:]; self.searchBackoff = [:]; self.tick() } }

    // MARK: Tracking

    /// A full tree search runs only when the cached element is gone, and at most every third poll for a missing target.
    private func locate(_ window: TutorWindowInfo, _ spec: TutorTargetSpec, key: String, pinned: AXUIElement?) -> TutorTargetMatch? {
        if spec.highlightsWindow || pinned != nil { return tutorFindTarget(in: window, spec: spec, pinned: pinned) }
        let key = key + "|" + String(describing: spec)
        if let el = matchCache[key], let f = tutorFrame(el), f.width > 0, f.height > 0,
           tutorElement(tutorAX(el, kAXWindowAttribute)).map({ CFEqual($0, window.element) }) ?? true {
            return TutorTargetMatch(element: el, frame: f)
        }
        matchCache[key] = nil
        if let skip = searchBackoff[key], skip > 0 {
            searchBackoff[key] = skip - 1
            return spec.rect.map { TutorTargetMatch(element: nil, frame: $0.absolute(inTopLeftWindow: window.frame)) }
        }
        let found = tutorFindTarget(in: window, spec: spec, pinned: nil)
        if let el = found?.element { matchCache[key] = el; searchBackoff[key] = 0 } else { searchBackoff[key] = 2 }
        return found
    }

    /// One read-only observation of the target window, control and expectation; feeds the engine and re-renders.
    private func tick() {
        guard let (e, app, hint, pins) = cond.withLock({ () -> (TutorEngine, NSRunningApplication, String?, [String: AXUIElement])? in
            guard let e = engine, e.isActive, let app else { return nil }
            return (e, app, windowHint, pinned)
        }) else { return }
        if cacheSession != e.state.id { matchCache = [:]; searchBackoff = [:]; cacheSession = e.state.id }
        let step = e.currentStep
        let window = app.isTerminated ? nil : tutorForegroundWindow(pid: app.processIdentifier, hint: hint)
        let resolution: TutorResolutionState, match: TutorTargetMatch?
        if let window, !window.minimized {
            match = locate(window, step.target, key: step.id, pinned: pins[step.id])
            if step.target.highlightsWindow { resolution = .windowOnly(frame: window.frame) }
            else if let match {
                let h = CGDisplayBounds(CGMainDisplayID()).height
                let c = TutorLayout.spotlightCutout(targetFrame: TutorLayout.appKitRect(fromTopLeft: match.frame, primaryScreenHeight: h),
                                                    windowFrame: TutorLayout.appKitRect(fromTopLeft: window.frame, primaryScreenHeight: h))
                resolution = c.offscreenEdge.map { .offscreen(edge: $0, windowFrame: window.frame) } ?? .focused(frame: match.frame, clipped: !c.clippedEdges.isEmpty)
            } else { resolution = .targetNotFound(windowFrame: window.frame) }
        } else { match = nil; resolution = .windowHidden }
        var observation: TutorObservation?
        if let expect = step.expect {
            if let spec = expect.target, let window, !window.minimized {
                observation = tutorProbeExpectation(window: window, match: locate(window, spec, key: step.id + "#expect", pinned: pins[step.id + "#expect"]))
            } else if expect.target != nil || window == nil || window?.minimized == true {
                observation = tutorProbeExpectation(window: nil, match: nil)
            } else {
                observation = tutorProbeExpectation(window: window, match: step.target.highlightsWindow ? nil : match)
            }
        }
        let front = frontmostPID() == app.processIdentifier
        var autoRevision: Int?
        cond.withLock {
            guard var now = engine, now.isActive, now.state.id == e.state.id, now.state.current == e.state.current,
                  now.currentStep.target == step.target, now.currentStep.expect == step.expect else { return }
            let before = now.state.revision
            now.setResolution(resolution)
            if let observation, now.evaluate(observation), now.state.autoAdvanceRevision != nil { autoRevision = now.state.revision }
            engine = now
            windowFrame = window?.frame; windowTitle = window?.title; appFrontmost = front
            targetFrame = step.target.highlightsWindow ? window?.frame : match?.frame
            if now.state.revision != before { cond.broadcast() }
        }
        if let r = autoRevision {
            queue.asyncAfter(deadline: .now() + 0.9) {
                let advanced = self.cond.withLock { () -> Bool in
                    guard var e = self.engine, e.fireAutoAdvance(expectedRevision: r) else { return false }
                    self.engine = e; self.cond.broadcast(); return true
                }
                if advanced { self.afterTransition(); self.tick() }
            }
        }
        render()
    }

    // MARK: Overlay (main thread)

    private func render() { DispatchQueue.main.async { self.renderNow() } }

    private func renderNow() {
        guard let (e, app, win, target, title, front) = cond.withLock({ () -> (TutorEngine, NSRunningApplication, CGRect?, CGRect?, String?, Bool)? in
            guard let e = engine, let app else { return nil }
            return (e, app, windowFrame, targetFrame, windowTitle, appFrontmost)
        }) else { closeWindows(); return }
        if !e.isActive && e.state.status == .cancelled { closeWindows(); return }
        let pane = self.pane ?? makePane()
        let content = TutorPaneContent(engine: e, windowName: title, appFrontmost: front)
        pane.render(content, appIcon: app.icon)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let winAK = win.map { TutorLayout.appKitRect(fromTopLeft: $0, primaryScreenHeight: primaryHeight) }
        let targetAK = target.map { TutorLayout.appKitRect(fromTopLeft: $0, primaryScreenHeight: primaryHeight) }
        let screen = winAK.flatMap { w in NSScreen.screens.first { $0.frame.contains(CGPoint(x: w.midX, y: w.midY)) } } ?? NSScreen.main ?? NSScreen.screens.first
        if let screen {
            let vis = screen.visibleFrame
            let anchor = winAK ?? CGRect(x: vis.maxX - 1, y: vis.maxY - 1, width: 1, height: 1)
            let placed = TutorLayout.placePane(windowFrame: anchor, targetFrame: targetAK, screenVisibleFrame: vis,
                                               paneSize: pane.frame.size, userOrigin: userOrigin)
            if placed.frame.integral != pane.frame.integral { pane.place(placed.frame) }
        }
        if !pane.isVisible { pane.orderFrontRegardless() }

        let spotlight = self.spotlight ?? makeSpotlight()
        let resolution = e.state.resolution
        let showable: Bool = { if case .targetNotFound = resolution { return false }; if case .windowHidden = resolution { return false }; return resolution != nil }()
        if e.isActive, front, showable, let winAK, let screen {
            var offscreen: TutorEdge?
            if case .offscreen(let edge, _) = resolution { offscreen = edge }
            let model = TutorSpotlightModel(windowFrame: winAK, screenFrame: screen.frame,
                                            target: e.currentStep.target.highlightsWindow ? nil : targetAK, offscreenEdge: offscreen,
                                            tone: content.tone, callout: content.callout,
                                            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            if spotlight.model != model { spotlight.render(model) }
            if !spotlight.isVisible { spotlight.orderFrontRegardless() }
        } else if spotlight.isVisible { spotlight.hideSpotlight() }
        publishCompanion(e, tone: content.tone, window: win, target: target, paneAppKit: pane.frame, primaryHeight: primaryHeight)
    }

    /// Companion `tutor`: tone, progress and resolution only, never copy, app or window names. Avoid rectangles cover the
    /// target window, the spotlight target and the placed pane (AppKit frame flipped back to top-left points). A protected
    /// surface is published as `protected` with no geometry or counts.
    private func publishCompanion(_ e: TutorEngine, tone: TutorTone, window: CGRect?, target: CGRect?, paneAppKit: CGRect, primaryHeight: CGFloat) {
        guard let resolution = e.state.resolution, !e.state.steps.isEmpty else { return }
        let summary = CompanionTutorSummary(
            tone: companionTone(tone), stepVerified: e.currentStep.status == .verified, completed: e.state.status == .completed,
            resolution: companionResolution(resolution), current: min(e.state.current + 1, e.state.steps.count), total: e.state.steps.count)
        let pane = CGRect(x: paneAppKit.minX, y: primaryHeight - paneAppKit.maxY, width: paneAppKit.width, height: paneAppKit.height)
        let frames = [window, target, primaryHeight > 0 ? pane : nil].compactMap { $0 }
        CompanionBridge.shared.setTutor(summary, protectedSurface: e.state.protectedSurface, avoid: frames)
    }
    private func companionTone(_ tone: TutorTone) -> CompanionTutorTone {
        switch tone {
        case .active: .active
        case .verified: .verified
        case .protected: .protected
        case .warning: .warning
        }
    }
    private func companionResolution(_ r: TutorResolutionState) -> CompanionTutorResolution {
        switch r {
        case .focused: .focused
        case .windowOnly: .windowOnly
        case .offscreen: .offscreen
        case .windowHidden: .windowHidden
        case .targetNotFound: .targetNotFound
        }
    }

    private func makePane() -> TutorPaneWindow {
        let p = TutorPaneWindow()
        p.onAction = { [weak self] action in self?.paneAction(action) }
        pane = p; return p
    }
    private func makeSpotlight() -> TutorSpotlightWindow { let s = TutorSpotlightWindow(); spotlight = s; return s }

    private func paneAction(_ action: TutorPaneAction) {
        switch action {
        case .next: try? mutate { try $0.advance(by: .user) }; refresh()
        case .prev: try? mutate { try $0.back(by: .user) }; refresh()
        case .skip: try? mutate { try $0.skip(by: .user) }; refresh()
        case .recheck: spotlight?.pulse(); recheck()
        case .close: stop(event: "user_close")
        case .focusTarget, .bringFront: bringFront(); refresh()
        case .collapse, .checklist: render()
        case .moved(let origin): userOrigin = origin
        }
    }

    private func closeWindows() {
        CompanionBridge.shared.clearTutor()
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
        spotlight?.hideSpotlight(); spotlight?.close(); spotlight = nil
        pane?.onAction = nil; pane?.orderOut(nil); pane?.close(); pane = nil
        userOrigin = nil
    }
}

/// MCP entry for `tutor`. Highlight-only: protected apps are labelled, never blocked or operated.
func tutorTool(_ args: [String: Any]) throws -> [String: Any] {
    let session = currentSession
    return try TutorRuntime.shared.tool(args, session: session, isCancelled: { session?.requestCancelled ?? false })
}
