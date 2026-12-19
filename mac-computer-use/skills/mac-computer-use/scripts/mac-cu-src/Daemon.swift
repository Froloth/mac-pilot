// Menu bar daemon (`mac-cu --daemon`, from mac-cu.app) and thin MCP stdio client.
import AppKit

let supportFolder = savedAllowList.deletingLastPathComponent()
let daemonSocket = supportFolder.appendingPathComponent("daemon.sock")
let daemonBundle = supportFolder.appendingPathComponent("mac-cu.app")
let daemonBundleID = "com.kakao.mac-cu"
let toolNames = ["act": "앱 조작", "get_app_state": "창 읽기", "browser": "브라우저", "tutor": "튜터"]

func isNewer(_ a: String, than b: String) -> Bool {
    let parts = { (s: String) in s.split(separator: ".").map { Int($0) ?? 0 } }
    return parts(b).lexicographicallyPrecedes(parts(a))
}
func writeLine(_ fd: Int32, _ message: [String: Any]) -> Bool {
    guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return false }
    data.append(0x0a); return writeAll(fd, data)
}
func exchange(_ fd: Int32, _ message: [String: Any]) -> [String: Any]? {
    let setTimeout = { (s: Int) in var tv = timeval(tv_sec: s, tv_usec: 0); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) }
    setTimeout(10); defer { setTimeout(0) }
    guard writeLine(fd, message) else { return nil }
    var reply: [String: Any]?; readLines(fd) { reply = parseJSONDict($0); return false }; return reply
}

// MARK: - Daemon

final class AgentSession: AppApprovalSession {
    let activityID = UUID(), fd: Int32, connectedAt = Date()
    let dispatchQueue = DispatchQueue(label: "mac-cu.session")
    var lastEndedDesktopChain: (id: String, app: NSRunningApplication)?
    var agent = "?", version = "", identity: AgentIdentity?, approvedApps: Set<String> = []
    var remoteLeases: [String: RemoteAppLease] = [:] // Owned by handleQueue, like approvedApps.
    var approvalLabel: String { identity?.label ?? "mac-cu · \(activityID.uuidString)" }
    var current: (tool: String, target: String, started: Date)?
    var queuedState: (resource: String, position: Int, since: Date)?
    private let lock = NSLock()
    private var disconnected = false, requestID = "", cancelledIDs: Set<String> = []

    init(fd: Int32) { self.fd = fd }
    private let writeLock = NSLock()
    /// tutor wait replies come from another queue than handleQueue; keep JSON lines whole.
    func write(_ message: [String: Any]) { writeLock.withLock { _ = writeLine(fd, message) } }
    func beginRequest(_ id: Any?) { lock.withLock { requestID = id.map { String(reflecting: $0) } ?? "" } }
    func cancelRequest(_ id: Any) { lock.withLock { _ = cancelledIDs.insert(String(reflecting: id)) } }
    func endRequest() { lock.withLock { cancelledIDs.remove(requestID); requestID = "" } }
    func disconnect() { lock.withLock { disconnected = true } }
    var requestCancelled: Bool { lock.withLock { disconnected || cancelledIDs.contains(requestID) } }
    var activityRequestID: String { lock.withLock { requestID } }
    /// Cancellation of one request served off handleQueue (tutor wait).
    func isCancelled(_ id: Any) -> Bool { lock.withLock { disconnected || cancelledIDs.contains(String(reflecting: id)) } }
    func forget(_ id: Any) { lock.withLock { _ = cancelledIDs.remove(String(reflecting: id)) } }
    func coordinationHolder(tool: String, purpose: String? = nil) -> CoordinationHolder {
        CoordinationHolder(
            sessionID: activityID.uuidString, label: approvalLabel,
            agent: identity?.agent ?? agent, project: identity?.project ?? "",
            pid: identity?.pid ?? getpid(), processStart: identity?.processStart,
            tool: tool, acquiredAt: Date(), purpose: purpose
        )
    }
}

let connectionsLock = NSLock()
var connections: [AgentSession] = [], currentSession: AgentSession?, menuBar: MenuBar?
let handleQueue = DispatchQueue(label: "mac-cu.handle", autoreleaseFrequency: .workItem)
let coordination = CoordinationCoordinator()

private func canonicalCoordinationAppKey(_ raw: String) -> String {
    let wanted = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !wanted.isEmpty else { return wanted }
    let visible = DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }
        .filter { [.regular, .accessory].contains($0.activationPolicy) }
    if case .one(let idx) = matchApp(visible.map(identity), wanted: wanted) {
        let matched = visible[idx]
        return (matched.bundleIdentifier ?? matched.localizedName ?? wanted).lowercased()
    }
    return wanted
}

private func acquireCoordinationResources(for toolName: String, args: [String: Any], session: AgentSession,
                                          isCancelled: @escaping () -> Bool) throws -> (transient: [CoordinationResource], checkFocus: Bool, checkTutor: Bool) {
    func waitError(_ res: CoordinationResource, _ outcome: CoordinationAcquireOutcome) -> ToolError {
        switch outcome {
        case .timedOut(let holder, let pos):
            return ToolError("\(res.label) is held by \(holder.label) (PID \(holder.pid), queue #\(pos)). Retry after they finish or increase wait.", reason: .resourceBusy)
        case .cancelled:
            return ToolError("Cancelled while waiting for \(res.label).", reason: .cancelled)
        case .acquired:
            return ToolError("Unexpected coordination state.")
        }
    }
    func onQueue(_ res: CoordinationResource, since: Date) -> (Int) -> Void {
        return { pos in
            connectionsLock.withLock {
                session.queuedState = pos > 0 ? (res.label, pos, since) : nil
            }
            DispatchQueue.main.async { menuBar?.refreshStatus() }
        }
    }

    var transient: [CoordinationResource] = []
    let sessionID = session.activityID.uuidString
    do {
        switch toolName {
        case "act":
            if args.bool("end") == true { return ([], false, false) }
            let app = args.str("app") ?? ""
            let waitSeconds = max(0, min(args.dbl("wait") ?? 15, 120))
            let inputMode = modes()["input"] ?? "auto"
            let chain = args.str("chain")
            let explicitContinuation = chain.map { $0 != "begin" } ?? false
            let needsFocus = chain != nil || args.bool("foreground") == true || inputMode == "foreground"
            let holder = session.coordinationHolder(tool: "act", purpose: app.isEmpty ? nil : app)
            let since = Date()
            if !explicitContinuation {
                let focusOutcome = needsFocus
                    ? coordination.acquire(resource: .desktopFocus, holder: holder, waitSeconds: waitSeconds,
                                            isCancelled: isCancelled, onQueuePosition: onQueue(.desktopFocus, since: since))
                    : coordination.waitUntilFree(resource: .desktopFocus, waiter: holder, waitSeconds: waitSeconds,
                                                isCancelled: isCancelled, onQueuePosition: onQueue(.desktopFocus, since: since))
                guard case .acquired = focusOutcome else { throw waitError(.desktopFocus, focusOutcome) }
                if needsFocus { transient.append(.desktopFocus) }
            }
            if !app.isEmpty {
                let appRes = CoordinationResource.app(canonicalCoordinationAppKey(app))
                let appOutcome = coordination.acquire(resource: appRes, holder: holder, waitSeconds: waitSeconds,
                                                      isCancelled: isCancelled, onQueuePosition: onQueue(appRes, since: since))
                guard case .acquired = appOutcome else { throw waitError(appRes, appOutcome) }
                transient.append(appRes)
            }
            return (transient, needsFocus, false)

        case "browser":
            let action = args.str("action") ?? ""
            let readOnly = ["tabs", "page", "screenshot", "network", "response_body", "console", "cookies", "wait"]
            guard !readOnly.contains(action) else { return ([], false, false) }
            let waitSeconds = max(0, min(args.dbl("wait") ?? 15, 120))
            let engine = args.str("engine") ?? "apple_events"
            let browserRes = CoordinationResource.browser(engine)
            let holder = session.coordinationHolder(tool: "browser", purpose: action)
            let since = Date()
            let focusOutcome = coordination.waitUntilFree(resource: .desktopFocus, waiter: holder, waitSeconds: waitSeconds,
                                                        isCancelled: isCancelled, onQueuePosition: onQueue(.desktopFocus, since: since))
            guard case .acquired = focusOutcome else { throw waitError(.desktopFocus, focusOutcome) }
            let browserOutcome = coordination.acquire(resource: browserRes, holder: holder, waitSeconds: waitSeconds,
                                                      isCancelled: isCancelled, onQueuePosition: onQueue(browserRes, since: since))
            guard case .acquired = browserOutcome else { throw waitError(browserRes, browserOutcome) }
            return ([browserRes], false, false)

        case "tutor":
            guard args.str("action") == "start" else { return ([], false, false) }
            let waitSeconds = max(0, min(args.dbl("wait") ?? 0, 120))
            let app = args.str("app") ?? ""
            let holder = session.coordinationHolder(tool: "tutor", purpose: app.isEmpty ? nil : app)
            let since = Date()
            let outcome = coordination.acquire(resource: .tutor, holder: holder, waitSeconds: waitSeconds,
                                               isCancelled: isCancelled, onQueuePosition: onQueue(.tutor, since: since))
            guard case .acquired = outcome else { throw waitError(.tutor, outcome) }
            return ([], false, true)

        default:
            return ([], false, false)
        }
    } catch {
        for r in transient { coordination.release(resource: r, sessionID: sessionID) }
        throw error
    }
}

func withCoordinationNotices(_ result: [String: Any], sessionID: String) -> [String: Any] {
    let waiting = coordination.waiters(for: sessionID)
    guard !waiting.isEmpty else { return result }
    var out = result
    var info = out.dict("structuredContent") ?? [:]
    var waitRows: [[String: Any]] = []
    var lines: [String] = []
    for (resource, waiters) in waiting {
        for (idx, w) in waiters.enumerated() {
            waitRows.append([
                "resource": resource.key, "resourceLabel": resource.label, "position": idx + 1,
                "session": w.sessionID, "label": w.label, "agent": w.agent, "project": w.project, "pid": Int(w.pid),
            ])
        }
        let names = waiters.map(\.label).joined(separator: ", ")
        lines.append("Coordination: \(names) waiting for \(resource.label).")
    }
    info["coordination"] = ["waiting": waitRows]
    out["structuredContent"] = info
    var content = out.dicts("content") ?? []
    let note = lines.joined(separator: " ")
    if let first = content.first, first.str("type") == "text", let text = first.str("text") {
        content[0]["text"] = text.isEmpty ? note : text + "\n\n" + note
    } else {
        content.append(["type": "text", "text": note])
    }
    out["content"] = content
    return out
}

/// SIGINT/SIGTERM/SIGHUP arrive as dispatch sources on the main queue, never in a C handler, and are retained here.
private var daemonSignalSources: [DispatchSourceSignal] = []

func quitDaemon() -> Never {
    releaseActiveDesktopFocusOnShutdown()
    TutorRuntime.shared.stopAll()
    coordination.releaseAll(sessionID: "")
    CompanionBridge.shared.stop()
    if Bundle.main.bundleIdentifier == daemonBundleID { unlink(daemonSocket.path) }
    exit(0)
}

func runDaemon() -> Never {
    guard Bundle.main.bundleIdentifier == daemonBundleID else { fputs("--daemon runs only from \(daemonBundle.path) (setup.py builds it).\n", stderr); exit(1) }
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { quitDaemon() }
        source.resume(); daemonSignalSources.append(source)
    }
    if let other = connectSocket(daemonSocket) { close(other); exit(0) }
    try? FileManager.default.createDirectory(at: supportFolder, withIntermediateDirectories: true)
    unlink(daemonSocket.path)
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    guard withAddress(daemonSocket, { bind(server, $0, $1) }) == 0, listen(server, 16) == 0 else { exit(1) }
    chmod(daemonSocket.path, 0o600)
    let host = executablePath(of: getpid())
    Thread.detachNewThread { while true { if let c = acceptClient(server) { Thread.detachNewThread { serve(c, host: host) } } } }
    NSApplication.shared.setActivationPolicy(.accessory)
    _ = resolveLayoutKey(for: "a") // warm keyboard layout cache on the main thread before worker threads call it
    if let path = Bundle.main.path(forResource: "AppIcon", ofType: "icns") { NSApp.applicationIconImage = NSImage(contentsOfFile: path) }
    menuBar = MenuBar(); NSApp.delegate = menuBar
    // Companion Protocol v1 (one-way, authenticated subscriber only). Its queue never blocks handleQueue.
    CompanionBridge.shared.start()
    coordination.onChange = {
        DispatchQueue.main.async {
            menuBar?.refreshStatus()
            // Counted from a snapshot taken outside the coordination lock; only the boolean leaves the process.
            CompanionBridge.shared.setQueued(coordination.snapshot().totalWaiters > 0)
        }
    }
    NSApplication.shared.run(); quitDaemon()
}

private func daemonStatusPayload(excluding sessionID: UUID? = nil) -> [String: Any] {
    let sessionRows = connectionsLock.withLock {
        connections.compactMap { c -> [String: Any]? in
            if c.activityID == sessionID { return nil }
            if c.identity == nil && c.agent == "?" { return nil }
            var row: [String: Any] = [
                "id": c.activityID.uuidString,
                "agent": c.identity?.agent ?? c.agent,
                "project": c.identity?.project ?? "",
                "label": c.identity?.label ?? c.agent,
                "pid": Int(c.identity?.pid ?? 0),
                "alive": c.identity.map { isProcessAlive(pid: $0.pid, start: $0.processStart) } ?? true,
                "connectedAt": Int(c.connectedAt.timeIntervalSince1970),
            ]
            if let cur = c.current {
                row["state"] = "busy"; row["tool"] = cur.tool; row["target"] = cur.target
                row["elapsedSeconds"] = (Date().timeIntervalSince(cur.started) * 10).rounded() / 10
            } else if let q = c.queuedState {
                row["state"] = "queued"; row["resource"] = q.resource; row["position"] = q.position
                row["elapsedSeconds"] = (Date().timeIntervalSince(q.since) * 10).rounded() / 10
            } else {
                row["state"] = "idle"
            }
            return row
        }
    }
    var payload = coordination.statusJSON(sessions: sessionRows)
    payload["mac-cu"] = "status"
    payload["version"] = bundleVersion
    payload["running"] = true
    if let tutor = TutorRuntime.shared.menuStatus { payload["tutor"] = tutor }
    return payload
}

func serve(_ fd: Int32, host: String?) {
    if let peer = refusal(of: fd, host: host) {
        _ = writeLine(fd, ["mac-cu": "hello", "error": "The mac-cu daemon refused \(peer): only mac-cu at \(host ?? daemonBundle.path) may use it. Run setup.py again."])
        close(fd); return
    }
    let conn = AgentSession(fd: fd)
    connectionsLock.withLock { connections.append(conn) }
    DispatchQueue.main.async { menuBar?.refreshStatus() }
    readLines(fd) { line in
        guard let msg = parseJSONDict(line) else { return true }
        switch msg.str("mac-cu") {
        case "hello":
            conn.agent = msg.str("agent") ?? "?"; conn.version = msg.str("version") ?? ""
            let id = agentIdentity(hello: msg, agent: conn.agent, peer: peerProcess(of: fd))
            connectionsLock.withLock { conn.identity = id }
            conn.write(["mac-cu": "hello", "version": bundleVersion])
            DispatchQueue.main.async { menuBar?.refreshStatus() }
        case "status":
            conn.write(daemonStatusPayload(excluding: conn.activityID))
        case "quit": quitDaemon()
        case "permissions":
            handleQueue.async {
                currentSession = conn; defer { currentSession = nil }
                let ax = requestAccessibility(), sr = requestScreenRecording()
                conn.write(["mac-cu": "permissions", "accessibility": ax, "screenRecording": sr,
                            "text": (ax ? "The accessibility API is allowed." : accessibilityHelp) + "\n"
                                + (sr ? "Screen Recording is allowed." : screenRecordingHelp)])
            }
        case .some: break
        case nil:
            if msg.str("method") == "notifications/cancelled" {
                if let id = msg.dict("params")?["requestId"] { conn.cancelRequest(id) }; return true
            }
            // tutor wait blocks up to 120 s on the user; serve it beside handleQueue so other calls keep running.
            if msg.str("method") == "tools/call", let id = msg["id"], let params = msg.dict("params"), params.str("name") == "tutor",
               let args = params.dict("arguments"), args.str("action") == "wait" {
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { conn.forget(id) }
                    var result: [String: Any]
                    do { result = try TutorRuntime.shared.tool(args, session: conn, isCancelled: { conn.isCancelled(id) }) }
                    catch let e as ToolError { result = withRecovery(textResult(e.message, isError: true), reason: e.reason) }
                    catch { result = withRecovery(textResult("\(error)", isError: true), reason: .unknown) }
                    result = withCoordinationNotices(result, sessionID: conn.activityID.uuidString)
                    conn.write(["jsonrpc": "2.0", "id": id, "result": result])
                }
                return true
            }
            conn.dispatchQueue.async {
                let reqID = msg["id"]
                let method = msg.str("method")
                let params = msg.dict("params") ?? [:]
                let toolName = params.str("name") ?? ""
                let args = params.dict("arguments") ?? [:]
                var transient: [CoordinationResource] = []
                var checkFocus = false
                var checkTutor = false

                if method == "tools/call", let reqID {
                    do {
                        (transient, checkFocus, checkTutor) = try acquireCoordinationResources(
                            for: toolName, args: args, session: conn, isCancelled: { conn.isCancelled(reqID) }
                        )
                    } catch let e as ToolError {
                        conn.forget(reqID)
                        conn.write(["jsonrpc": "2.0", "id": reqID, "result": refusalResult(e)])
                        return
                    } catch {
                        conn.forget(reqID)
                        conn.write(["jsonrpc": "2.0", "id": reqID, "result": refusalResult(ToolError("\(error)"))])
                        return
                    }
                }

                handleQueue.sync {
                    currentSession = conn; conn.beginRequest(reqID)
                    defer {
                        conn.endRequest(); currentSession = nil
                        if let reqID { conn.forget(reqID) }
                        for r in transient {
                            if r == .desktopFocus, checkFocus, desktopHold?.owner === conn { continue }
                            coordination.release(resource: r, sessionID: conn.activityID.uuidString)
                        }
                        if checkTutor, !TutorRuntime.shared.isOwned(by: conn) {
                            coordination.release(resource: .tutor, sessionID: conn.activityID.uuidString)
                        }
                    }
                    if method == "tools/call" {
                        let target = ["app", "page", "engine"].lazy.compactMap { args.str($0) }.first ?? ""
                        connectionsLock.withLock { conn.current = (toolName, target, Date()); conn.queuedState = nil }
                        DispatchQueue.main.async { menuBar?.showBusy(true) }
                    }
                    if let reply = handle(msg) { conn.write(reply) }
                    connectionsLock.withLock { conn.current = nil }
                    DispatchQueue.main.async { menuBar?.showBusy(false) }
                }
            }
        }
        return true
    }
    conn.disconnect()
    TutorRuntime.shared.stopIfOwned(by: conn)
    coordination.releaseAll(sessionID: conn.activityID.uuidString)
    handleQueue.async {
        conn.remoteLeases.removeAll()
        releaseDesktopFocus(owner: conn); desktopForgetAttempts(conn)
        sessions.values.forEach { $0.lastRenderedByClient.removeValue(forKey: conn.activityID) }
    }
    connectionsLock.withLock { connections.removeAll { $0 === conn } }
    DispatchQueue.main.async { menuBar?.refreshStatus() }
    conn.dispatchQueue.async { handleQueue.async { close(fd) } }
}

// MARK: - The menu

let modeNames = ["input": "조작 방식", "show": "작업 표시"]
let modeLabels = ["auto": "auto · 뒤에서 조작하고, 안 될 때만 앞으로", "background": "background · 항상 뒤에서만",
                  "foreground": "foreground · 매번 앞으로 가져와 조작",
                  "glow": "glow · 빛과 포인터", "steps": "steps · 빛·포인터와 목표·단계", "off": "off · 표시 없음"]

private final class MenuAction {
    let run: () -> Void, valid: (() -> Bool)?
    init(_ run: @escaping () -> Void, valid: (() -> Bool)? = nil) { self.run = run; self.valid = valid }
}

final class MenuBar: NSObject, NSMenuDelegate, NSApplicationDelegate, NSMenuItemValidation {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var updateTitle = "업데이트 확인…", newVersion: String?
    private var busyFlag = false

    override init() {
        super.init()
        showBusy(false); item.menu = menu; menu.delegate = self
        let main = NSMenu(), appMenu = NSMenu(), edit = NSMenu(title: "편집")
        add(appMenu, "mac-cu 종료", key: "q") { quitDaemon() }
        for (title, sel, key) in [("실행 취소", "undo:", "z"), ("다시 실행", "redo:", "Z"), ("오려두기", "cut:", "x"),
                                  ("복사", "copy:", "c"), ("붙여넣기", "paste:", "v"), ("모두 선택", "selectAll:", "a")] {
            add(edit, title, key: key.lowercased(), mods: key == "Z" ? [.command, .shift] : [.command],
                valid: { NSApp.keyWindow?.firstResponder is NSTextView }) {
                guard let ed = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
                if sel == "undo:" { ed.undoManager?.undo() } else if sel == "redo:" { ed.undoManager?.redo() }
                else { NSApp.sendAction(NSSelectorFromString(sel), to: ed, from: nil) }
            }
        }
        for (title, sub) in [("mac-cu", appMenu), ("편집", edit)] { add(main, title, submenu: sub) }
        NSApp.mainMenu = main
    }

    private func add(_ target: NSMenu, _ title: String, key: String = "", mods: NSEvent.ModifierFlags? = nil,
                     state: NSControl.StateValue = .off, enabled: Bool = true,
                     submenu: NSMenu? = nil, _ work: (() -> Void)? = nil) {
        addValidated(target, title, key: key, mods: mods, state: state, enabled: enabled, submenu: submenu, valid: nil, work)
    }
    private func add(_ target: NSMenu, _ title: String, key: String = "", mods: NSEvent.ModifierFlags? = nil,
                     state: NSControl.StateValue = .off, enabled: Bool = true,
                     submenu: NSMenu? = nil, valid: @escaping () -> Bool, _ work: @escaping () -> Void) {
        addValidated(target, title, key: key, mods: mods, state: state, enabled: enabled, submenu: submenu, valid: valid, work)
    }
    private func addValidated(_ target: NSMenu, _ title: String, key: String, mods: NSEvent.ModifierFlags?,
                              state: NSControl.StateValue, enabled: Bool,
                              submenu: NSMenu?, valid: (() -> Bool)?, _ work: (() -> Void)?) {
        let entry = makeMenuItem(title, action: work != nil ? #selector(runMenuAction(_:)) : nil, target: work != nil ? self : nil,
                                 key: key, rep: work.map { MenuAction($0, valid: valid) }, state: state, enabled: enabled)
        if let mods { entry.keyEquivalentModifierMask = mods }
        entry.submenu = submenu; target.addItem(entry)
    }
    private func addLabels(_ target: NSMenu, _ lines: [String]) { lines.forEach { target.addItem(makeMenuItem($0, enabled: false)) } }
    @objc private func runMenuAction(_ s: NSMenuItem) { (s.representedObject as? MenuAction)?.run() }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { (item.representedObject as? MenuAction)?.valid?() ?? true }

    func showBusy(_ busy: Bool) {
        busyFlag = busy
        refreshStatus()
    }

    func refreshStatus() {
        let snap = coordination.snapshot()
        let activeSessions = connectionsLock.withLock { connections.contains { $0.current != nil } }
        let busy = busyFlag || activeSessions || !snap.holders.isEmpty
        let sym = busy ? "rectangle.and.hand.point.up.left.filled" : "rectangle.and.hand.point.up.left"
        item.button?.image = NSImage(systemSymbolName: sym, accessibilityDescription: "mac-cu")
        item.button?.imagePosition = .imageLeft
        let waiters = snap.totalWaiters
        item.button?.title = waiters > 0 ? " 대기 \(waiters)" : ""
        item.button?.toolTip = waiters > 0 ? "mac-cu \(bundleVersion) · 대기열 \(waiters)" : "mac-cu \(bundleVersion)"
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { quitDaemon() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        addLabels(menu, ["mac-cu \(bundleVersion)"])
        menu.addItem(.separator())
        let sessions = connectionsLock.withLock {
            connections.map { ($0.identity?.label ?? $0.agent, $0.identity?.pid ?? 0, $0.current, $0.queuedState) }
        }
        addLabels(menu, ["에이전트 세션"])
        addLabels(menu, sessions.isEmpty ? ["  연결된 세션 없음"] : sessions.map { label, pid, cur, queued in
            let pidTag = pid > 0 ? " (PID \(pid))" : ""
            if let cur {
                let elapsed = String(format: "%.1f초", Date().timeIntervalSince(cur.started))
                return "  " + [label + pidTag, toolNames[cur.tool] ?? cur.tool, cur.target, elapsed].filter { !$0.isEmpty }.joined(separator: " · ")
            }
            if let queued {
                let elapsed = String(format: "%.1f초", Date().timeIntervalSince(queued.since))
                return "  \(label)\(pidTag) · 대기열 #\(queued.position) (\(queued.resource)) · \(elapsed)"
            }
            return "  \(label)\(pidTag) · 대기"
        })
        let snap = coordination.snapshot()
        if !snap.holders.isEmpty || !snap.queues.isEmpty {
            menu.addItem(.separator())
            addLabels(menu, ["점유 · 대기열"])
            let resources = Array(Set(snap.holders.keys).union(snap.queues.keys)).sorted { $0.key < $1.key }
            for res in resources {
                if let holder = snap.holders[res] {
                    let elapsed = String(format: "%.1f초", max(0, Date().timeIntervalSince(holder.acquiredAt)))
                    let title = "  \(res.label) · \(holder.label) · \(elapsed)"
                    if res == .desktopFocus {
                        let sub = NSMenu()
                        add(sub, "포커스 강제 해제") {
                            handleQueue.async {
                                if let h = desktopHold { _ = closeDesktopFocus(h) }
                                else { _ = coordination.forceRelease(resource: .desktopFocus) }
                            }
                        }
                        add(menu, title, submenu: sub)
                    } else {
                        addLabels(menu, [title])
                    }
                }
                for (idx, waiter) in (snap.queues[res] ?? []).enumerated() {
                    let elapsed = String(format: "%.1f초", max(0, Date().timeIntervalSince(waiter.enqueuedAt)))
                    addLabels(menu, ["    대기 #\(idx + 1) · \(waiter.label) (PID \(waiter.pid)) · \(elapsed)"])
                }
            }
        }
        if let tutor = TutorRuntime.shared.menuStatus {
            menu.addItem(.separator())
            addLabels(menu, [tutor])
            add(menu, "튜터 창 앞으로") { TutorRuntime.shared.bringFront() }
            add(menu, "튜터 종료") { TutorRuntime.shared.stop(event: "user_close") }
        }
        menu.addItem(.separator())
        for p in [Permission.accessibility, .screenRecording] {
            let ok = p.isGranted, name = p == .accessibility ? "손쉬운 사용" : "화면 기록"
            add(menu, "\(name) \(ok ? "✓" : "✗")", ok ? nil : { showPermissionGuide(p) })
        }
        menu.addItem(.separator())
        let current = modes()
        for choice in modeChoices {
            let sub = NSMenu()
            for v in choice.values {
                add(sub, modeLabels[v] ?? v, state: current[choice.name] == v ? .on : .off) { var m = modes(); m[choice.name] = v; _ = saveModes(m) }
            }
            add(menu, modeNames[choice.name] ?? choice.name, submenu: sub)
        }
        menu.addItem(.separator())
        add(menu, newVersion.map { "\($0)으로 업데이트" } ?? updateTitle) { showUpdateGuidance() }
        add(menu, "종료") { quitDaemon() }
    }
}

func showUpdateGuidance() {
    NSApplication.shared.setActivationPolicy(.accessory)
    let alert = NSAlert()
    alert.messageText = "mac-cu 수동 업데이트"
    alert.informativeText = "호스트에서 mac-computer-use@mac-pilot을 업데이트한 뒤, 설치된 스킬의 scripts/setup.py --agent codex (또는 claude)를 다시 실행하고 새 세션을 시작하세요."
    NSApp.activate(ignoringOtherApps: true); alert.runModal()
}
func runUpdateCommand() -> Never { showUpdateGuidance(); exit(0) }

// MARK: - Client

func openDaemon() {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-g", "-n", "-a", daemonBundle.path, "--args", "--daemon"]
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run(); p.waitUntilExit()
}
func stopDaemon(_ fd: Int32) { _ = writeLine(fd, ["mac-cu": "quit"]); readLines(fd) { _ in true }; close(fd) }

func connectDaemon(hello: [String: Any]) -> Int32? {
    for attempt in 0..<2 {
        var fd = connectSocket(daemonSocket)
        if fd == nil { openDaemon(); for _ in 0..<50 where fd == nil { usleep(100_000); fd = connectSocket(daemonSocket) } }
        guard let fd else { fputs("mac-cu.app did not start from \(daemonBundle.path). Run setup.py.\n", stderr); return nil }
        guard let reply = exchange(fd, hello) else { close(fd); fputs("The mac-cu daemon did not answer.\n", stderr); return nil }
        if let error = reply.str("error") { close(fd); fputs(error + "\n", stderr); return nil }
        if attempt == 1 || !isNewer(bundleVersion, than: reply.str("version") ?? "0") { return fd }
        stopDaemon(fd)
    }
    return nil
}

func runClient() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let installedPath = daemonBundle.appendingPathComponent("Contents/MacOS/mac-cu").path
    let startedFromInstallation = executablePath(of: getpid()) == installedPath, apps = parentApps()
    let agent = (apps.first(where: hasIcon) ?? apps.first).map { $0.deletingPathExtension().lastPathComponent } ?? "terminal"
    let identity = AgentIdentity.detect(environment: ProcessInfo.processInfo.environment, directory: FileManager.default.currentDirectoryPath, parent: getppid(), fallbackAgent: agent)
    let hello: [String: Any] = ["mac-cu": "hello", "version": bundleVersion, "agent": agent, "identity": identity.json]
    let lock = NSLock(); var sock: Int32?, pending: [Int32: [String: Any]] = [:]
    func key(_ id: Any) -> String { (id is String ? "s" : "n") + "\(id)" }
    func connection() -> Int32? {
        lock.withLock {
            if let sock { return sock }
            guard let fd = connectDaemon(hello: hello) else { return nil }
            sock = fd
            Thread.detachNewThread {
                readLines(fd) { line in
                    if let m = parseJSONDict(line), m["result"] != nil || m["error"] != nil, let id = m["id"] { lock.withLock { pending[fd]?[key(id)] = nil } }
                    FileHandle.standardOutput.write(line + Data([0x0a])); return true
                }
                let orphaned = lock.withLock { () -> [String: Any] in if sock == fd { sock = nil }; return pending.removeValue(forKey: fd) ?? [:] }
                close(fd)
                // A daemon that exits mid-call (crash or restart) would otherwise leave the caller waiting forever.
                for id in orphaned.values {
                    _ = writeLine(1, ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "The mac-cu daemon stopped before answering; the action may already have been delivered. Check the target state before retrying."]])
                }
            }
            return fd
        }
    }
    func checkInstallationBeforeRead() {
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while poll(&input, 1, -1) < 0 && errno == EINTR {}
        guard input.revents & Int16(POLLIN) != 0, startedFromInstallation, lock.withLock({ sock == nil }), executablePath(of: getpid()) != installedPath else { return }
        installedPath.withCString { var args: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: $0), nil]; _ = execv($0, &args) }
        perror("mac-cu could not reload its installed MCP client")
    }
    readLines(STDIN_FILENO, beforeReadAtBoundary: checkInstallationBeforeRead) { line in
        var sent = false
        for _ in 0..<2 where !sent {
            guard let fd = connection() else { break }
            let id = parseJSONDict(line)?["id"]
            if let id { lock.withLock { pending[fd, default: [:]][key(id)] = id } }
            sent = writeAll(fd, line + Data([0x0a]))
            if !sent { lock.withLock { if sock == fd { sock = nil }; if let id { pending[fd]?[key(id)] = nil } } }
        }
        if !sent, let id = parseJSONDict(line)?["id"] {
            _ = writeLine(1, ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": "mac-cu could not reach its daemon (see stderr). Run setup.py."]])
        }
        return true
    }
    exit(0)
}
func runQuitDaemonCommand() -> Never { if let fd = connectSocket(daemonSocket) { stopDaemon(fd) }; exit(0) }
func runStatusCommand(json: Bool) -> Never {
    guard let fd = connectSocket(daemonSocket), let reply = exchange(fd, ["mac-cu": "status"]) else {
        let empty: [String: Any] = ["running": false, "sessions": [], "holders": [], "queues": []]
        if json, let data = encodeJSON(empty) { print(String(decoding: data, as: UTF8.self)) }
        else { print("mac-cu daemon is not running.") }
        exit(0)
    }
    close(fd)
    if json, let data = encodeJSON(reply) {
        print(String(decoding: data, as: UTF8.self))
        exit(0)
    }
    let version = reply.str("version") ?? "?"
    let sessions = reply.dicts("sessions") ?? []
    let holders = reply.dicts("holders") ?? []
    let queues = reply.dicts("queues") ?? []
    print("mac-cu \(version) (running)")
    if let tutor = reply.str("tutor") { print("Tutor: \(tutor)") }
    print("Sessions (\(sessions.count)):")
    for s in sessions {
        let label = s.str("label") ?? "?"
        let pid = s.int("pid") ?? 0
        let state = s.str("state") ?? "idle"
        let tool = s.str("tool") ?? s.str("resource") ?? ""
        print("  - \(label) (PID \(pid)) [\(state)] \(tool)")
    }
    if !holders.isEmpty {
        print("Holders (\(holders.count)):")
        for h in holders {
            print("  - \(h.str("resourceLabel") ?? h.str("resource") ?? "?"): \(h.str("label") ?? "?") (PID \(h.int("pid") ?? 0))")
        }
    }
    if !queues.isEmpty {
        print("Queues (\(queues.count)):")
        for q in queues {
            let res = q.str("resourceLabel") ?? q.str("resource") ?? "?"
            let waiters = q.dicts("waiters") ?? []
            print("  - \(res): " + waiters.map { "#\($0.int("position") ?? 0) \($0.str("label") ?? "?")" }.joined(separator: ", "))
        }
    }
    exit(0)
}
