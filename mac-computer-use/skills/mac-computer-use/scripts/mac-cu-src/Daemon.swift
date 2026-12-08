// Menu bar daemon (`mac-cu --daemon`, from mac-cu.app) and thin MCP stdio client.
import AppKit

let supportFolder = savedAllowList.deletingLastPathComponent()
let daemonSocket = supportFolder.appendingPathComponent("daemon.sock")
let daemonBundle = supportFolder.appendingPathComponent("mac-cu.app")
let daemonBundleID = "com.kakao.mac-cu"
let toolNames = ["act": "앱 조작", "get_app_state": "창 읽기", "browser": "브라우저", "decide": "판단", "tutor": "튜터"]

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
    let activityID = UUID(), fd: Int32
    var lastEndedDesktopChain: (id: String, app: NSRunningApplication)?
    var agent = "?", version = "", identity: AgentIdentity?, env: [String: String] = [:], approvedApps: Set<String> = []
    var remoteLeases: [String: RemoteAppLease] = [:] // Owned by handleQueue, like approvedApps.
    var approvalLabel: String { identity?.label ?? "mac-cu · \(activityID.uuidString)" }
    var current: (tool: String, target: String, started: Date)?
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
}

let connectionsLock = NSLock()
var connections: [AgentSession] = [], currentSession: AgentSession?, menuBar: MenuBar?
let handleQueue = DispatchQueue(label: "mac-cu.handle", autoreleaseFrequency: .workItem)

func quitDaemon() -> Never {
    TutorRuntime.shared.stopAll()
    if Bundle.main.bundleIdentifier == daemonBundleID { unlink(daemonSocket.path) }
    exit(0)
}

func runDaemon() -> Never {
    guard Bundle.main.bundleIdentifier == daemonBundleID else { fputs("--daemon runs only from \(daemonBundle.path) (setup.py builds it).\n", stderr); exit(1) }
    signal(SIGPIPE, SIG_IGN)
    if let other = connectSocket(daemonSocket) { close(other); exit(0) }
    try? FileManager.default.createDirectory(at: supportFolder, withIntermediateDirectories: true)
    unlink(daemonSocket.path)
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    guard withAddress(daemonSocket, { bind(server, $0, $1) }) == 0, listen(server, 16) == 0 else { exit(1) }
    chmod(daemonSocket.path, 0o600)
    let host = executablePath(of: getpid())
    Thread.detachNewThread { while true { if let c = acceptClient(server) { Thread.detachNewThread { serve(c, host: host) } } } }
    NSApplication.shared.setActivationPolicy(.accessory)
    if let path = Bundle.main.path(forResource: "AppIcon", ofType: "icns") { NSApp.applicationIconImage = NSImage(contentsOfFile: path) }
    menuBar = MenuBar(); NSApp.delegate = menuBar; NSApplication.shared.run(); quitDaemon()
}

func serve(_ fd: Int32, host: String?) {
    if let peer = refusal(of: fd, host: host) {
        _ = writeLine(fd, ["mac-cu": "hello", "error": "The mac-cu daemon refused \(peer): only mac-cu at \(host ?? daemonBundle.path) may use it. Run setup.py again."])
        close(fd); return
    }
    let conn = AgentSession(fd: fd)
    connectionsLock.withLock { connections.append(conn) }
    readLines(fd) { line in
        guard let msg = parseJSONDict(line) else { return true }
        switch msg.str("mac-cu") {
        case "hello":
            conn.agent = msg.str("agent") ?? "?"; conn.version = msg.str("version") ?? ""
            let id = agentIdentity(hello: msg, agent: conn.agent, peer: peerProcess(of: fd))
            connectionsLock.withLock { conn.identity = id }
            conn.env = (msg["env"] as? [String: String] ?? [:]).filter { DecisionSettings.environmentNames.contains($0.key) }
            conn.write(["mac-cu": "hello", "version": bundleVersion])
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
                    let result: [String: Any]
                    do { result = try TutorRuntime.shared.tool(args, session: conn, isCancelled: { conn.isCancelled(id) }) }
                    catch let e as ToolError { result = textResult(e.message, isError: true) }
                    catch { result = textResult("\(error)", isError: true) }
                    conn.write(["jsonrpc": "2.0", "id": id, "result": result])
                }
                return true
            }
            handleQueue.async {
                currentSession = conn; conn.beginRequest(msg["id"]); defer { conn.endRequest(); currentSession = nil }
                let params = msg.dict("params") ?? [:]
                if msg.str("method") == "tools/call" {
                    let args = params.dict("arguments") ?? [:]
                    let target = ["app", "page", "engine"].lazy.compactMap { args.str($0) }.first ?? ""
                    connectionsLock.withLock { conn.current = (params.str("name") ?? "", target, Date()) }
                    DispatchQueue.main.async { menuBar?.showBusy(true) }
                }
                if let reply = handle(msg) { conn.write(reply) }
                connectionsLock.withLock { conn.current = nil }
                DispatchQueue.main.async { menuBar?.showBusy(false) }
            }
        }
        return true
    }
    conn.disconnect()
    TutorRuntime.shared.stopIfOwned(by: conn)
    handleQueue.async {
        conn.remoteLeases.removeAll()
        releaseDesktopFocus(owner: conn); desktopForgetAttempts(conn)
        sessions.values.forEach { $0.lastRenderedByClient.removeValue(forKey: conn.activityID) }
    }
    connectionsLock.withLock { connections.removeAll { $0 === conn } }
    handleQueue.async { close(fd) }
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

    override init() {
        super.init()
        showBusy(false); item.menu = menu; menu.delegate = self
        let main = NSMenu(), appMenu = NSMenu(), edit = NSMenu(title: "편집")
        add(appMenu, "설정…", key: ",") { DecisionSettingsWindow.shared.show() }
        appMenu.addItem(.separator())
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
        let sym = busy ? "rectangle.and.hand.point.up.left.filled" : "rectangle.and.hand.point.up.left"
        item.button?.image = NSImage(systemSymbolName: sym, accessibilityDescription: "mac-cu")
        item.button?.imagePosition = .imageLeft
        item.button?.toolTip = "mac-cu \(bundleVersion)"
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { quitDaemon() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        addLabels(menu, ["mac-cu \(bundleVersion)"])
        add(menu, "설정…", key: ",") { DecisionSettingsWindow.shared.show() }
        let sessions = connectionsLock.withLock { connections.map { ($0.identity?.label ?? $0.agent, $0.current) } }
        addLabels(menu, sessions.isEmpty ? ["연결된 세션 없음"] : sessions.map { agent, cur in
            guard let cur else { return "\(agent) · 대기" }
            let elapsed = String(format: "경과 %.1f초", Date().timeIntervalSince(cur.started))
            return [agent, toolNames[cur.tool] ?? cur.tool, cur.target, elapsed].filter { !$0.isEmpty }.joined(separator: " · ")
        })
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
    let env = ProcessInfo.processInfo.environment.filter { DecisionSettings.environmentNames.contains($0.key) }
    let identity = AgentIdentity.detect(environment: ProcessInfo.processInfo.environment, directory: FileManager.default.currentDirectoryPath, parent: getppid(), fallbackAgent: agent)
    let hello: [String: Any] = ["mac-cu": "hello", "version": bundleVersion, "agent": agent, "env": env, "identity": identity.json]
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
