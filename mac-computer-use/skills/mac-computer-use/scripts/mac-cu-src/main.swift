// mac-cu: MCP stdio server (client -> `mac-cu --daemon` over daemon.sock).
import AppKit

let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
let bundledAllowList = (Bundle.main.resourceURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    .appendingPathComponent("always-allow.txt")
let savedAllowList = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/mac-cu/always-allow.txt")

// MARK: - App approval

func askUser(app name: String, bundleID: String?, cancellation: ApprovalCancellation) -> AppApprovalDecision? {
    guard !cancellation.isCancelled else { return nil }
    let dialog = selfProcess(["--approve", name] + (bundleID.map { [$0] } ?? []))
    let done = DispatchSemaphore(value: 0)
    dialog.terminationHandler = { _ in done.signal() }
    guard (try? dialog.run()) != nil else { return nil }
    cancellation.setHandler {
        if dialog.isRunning { dialog.terminate() }
    }
    if done.wait(timeout: .now() + 180) == .timedOut { cancellation.cancel(); return nil }
    guard !cancellation.isCancelled, dialog.terminationReason == .exit else { return nil }
    return [0: .accept, 1: .decline, 2: .always][dialog.terminationStatus]
}

func runApprovalDialog(name: String, bundleID: String?) -> Never {
    do { try checkProtectedTarget(name: name, bundleID: bundleID) }
    catch let error as ToolError { fputs(error.message + "\n", stderr); exit(1) }
    catch { exit(1) }
    NSApplication.shared.setActivationPolicy(.accessory)
    let alert = NSAlert()
    alert.messageText = "Allow mac-cu to use “\(name)”?"
    alert.informativeText = "The agent (Claude Code or Codex) can read and operate this app until the session ends. Always Allow also allows it in later sessions (remove it from \(savedAllowList.path) to ask again)."
    for (title, key) in [("Allow", ""), ("Don’t Allow", "\r"), ("Always Allow", "")] { alert.addButton(withTitle: title).keyEquivalent = key }
    if let id = bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
        alert.icon = NSWorkspace.shared.icon(forFile: url.path)
    }
    NSApp.activate(ignoringOtherApps: true)
    alert.window.level = .floating
    let r = alert.runModal()
    exit(r == .alertFirstButtonReturn ? 0 : r == .alertThirdButtonReturn ? 2 : 1)
}

func alwaysAllowed() -> Set<String> {
    let text = [bundledAllowList, savedAllowList].compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    return Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty && !$0.hasPrefix("#") })
}

func saveAlwaysAllowed(_ name: String, bundleID: String?) {
    let line = (bundleID ?? name) + "\n"
    try? FileManager.default.createDirectory(at: savedAllowList.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let f = try? FileHandle(forWritingTo: savedAllowList) { f.seekToEndOfFile(); f.write(Data(line.utf8)); try? f.close() }
    else { try? line.write(to: savedAllowList, atomically: true, encoding: .utf8) }
}

private let brokerSigningAvailable = RemoteSudoBrokerClient.isSelfAppleSigned()

func approve(_ name: String, bundleID: String?) throws {
    try checkProtectedTarget(name: name, bundleID: bundleID)
    let client = currentSession
    try approveApp(name, bundleID: bundleID, session: client, sessionLabel: client?.approvalLabel ?? "mac-cu", broker: {
        guard client != nil else { return (nil, nil) }
        guard brokerSigningAvailable else {
            return (nil, "Remote approval is disabled because this mac-cu build is ad-hoc signed or lacks a valid Apple signature.")
        }
        return (RemoteSudoBrokerClient(), nil)
    }, allowed: alwaysAllowed, save: { saveAlwaysAllowed(name, bundleID: bundleID) },
       focusBusy: { client.map { desktopFocusBusy(owner: $0) } ?? false },
       askLocal: { cancellation in
           // Companion `approval` (no geometry) only while the local dialog / RemoteSudo race is actually waiting.
           let companion = CompanionBridge.shared.begin(.approval)
           defer { CompanionBridge.shared.end(companion) }
           return askUser(app: name, bundleID: bundleID, cancellation: cancellation)
       })
}

// MARK: - Tool schemas

private func p(_ t: String, _ d: String? = nil, e: [String]? = nil) -> [String: Any] {
    var o: [String: Any] = ["type": t]; if let d { o["description"] = d }; if let e { o["enum"] = e }; return o
}
private func s(_ d: String? = nil, e: [String]? = nil) -> [String: Any] { p("string", d, e: e) }
private func n(_ d: String? = nil) -> [String: Any] { p("number", d) }
private func i(_ d: String? = nil) -> [String: Any] { p("integer", d) }
private func b(_ d: String? = nil) -> [String: Any] { p("boolean", d) }
private func obj(_ props: [String: Any], req: [String]? = nil) -> [String: Any] {
    var o: [String: Any] = ["type": "object", "properties": props]; if let req { o["required"] = req }; return o
}
private func toolDef(_ name: String, _ desc: String, _ props: [String: Any], req: [String]? = nil) -> [String: Any] {
    ["name": name, "description": desc, "inputSchema": obj(props, req: req)]
}

private let guidesP = b("Element bounds and screenshot grid.")
private let engines = ["apple_events", "extension", "devtools"]
private let treeP: [String: Any] = ["type": "string", "enum": ["delta", "full"], "default": "delta", "description": "full forces complete tree/page."]

let actionSchema = obj([
    "type": s(e: ["click", "set_value", "type_text", "press_key", "select_text", "scroll", "perform", "menu", "click_at", "drag", "wait"]),
    "element": i(), "text": s(), "key": s(), "count": i(),
    "seconds": n("wait: max 10."), "button": s(e: ["left", "right"]),
    "direction": s(e: ["up", "down", "left", "right"]), "pages": n(),
    "action": s(), "path": ["type": "array", "items": s(), "description": "menu titles, outermost first"],
    "x": n(), "y": n(), "to_x": n(), "to_y": n(), "capture_id": s(),
], req: ["type"])

private let tutorTargetSchema = obj([
    "element": i("get_app_state number (non-protected apps)"), "identifier": s(), "title": s("Title/description/help, exact then substring"),
    "role": s("AXButton, AXCheckBox…"), "rect": p("object", "Window-relative fallback {x,y,width,height}"), "window_only": b(),
])
private let tutorStepProps: [String: Any] = [
    "title": s("One imperative line"), "detail": s(), "target_label": s("Control name shown to the user"), "target": tutorTargetSchema,
    "action_hint": s(e: ["click", "toggle", "type", "select", "menu", "review"]),
    "expect": obj(["kind": s(e: ["checked", "value_equals", "element_appears", "element_disappears", "window_title_contains", "any_change"]),
                   "value": p("string", "checked: boolean; value_equals/window_title_contains: string"), "target": tutorTargetSchema], req: ["kind"]),
    "auto_advance": b("Advance 0.9s after expect is met"),
]

let tools: [[String: Any]] = [
    toolDef("get_app_state", "Mac accessibility: read approved window, popover and status items before act; honor denial. Use latest AX numbers or top-left screenshot pixels.", [
        "app": s("Name/bundle ID."), "chain": s("Focus ID; reads do not renew."),
        "screenshot": b(), "guides": guidesP, "query": s(),
    ], req: ["app"]),
    toolDef("act", "Mac AX/mouse/keyboard: ordered actions stop on failure. Auto foreground retry requires one safe, confirmed ineffective background action, get_app_state without query, distinct expected and observed results and matching single-use receipt; background-only refuses.", [
        "app": s(), "actions": ["type": "array", "items": actionSchema], "tree": treeP,
        "foreground": b(), "receipt": s(),
        "expected": s(), "observed": s("Reconcile uncertain effects first."),
        "chain": s("begin, then returned ID; idle expiry 30s."), "end": b("Release chain without actions."),
        "screenshot": b(), "guides": guidesP, "goal": s(),
        "wait": n("Seconds to wait if another session holds the app or desktop focus, default 15."),
    ], req: ["app"]),
    toolDef("browser", "Browser DOM/JS: tabs → page → click/fill by number. Default apple_events needs JavaScript from Apple Events enabled; extension uses signed-in Chrome, devtools a separate profile; both add await, key and network.", [
        "action": s(e: ["tabs", "open", "navigate", "select_tab", "close_tab", "back", "forward", "reload", "page", "click", "fill", "key", "wait", "js", "screenshot", "network", "response_body", "console", "cookies", "quit"]),
        "engine": s(e: engines), "url": s(), "text": s(), "browser": s(),
        "tab": s(), "element": i(), "key": s(), "code": s(), "selector": s(),
        "seconds": n("wait: 10s, max 30."), "text_limit": i("page: 4000 chars default"),
        "filter": s("network URL substring"), "limit": i(),
        "request_id": s("network ID"),
        "read": b("click/fill/key/navigate/select_tab: include page delta."), "tree": treeP,
        "wait": n("Seconds to wait if another session holds this browser engine or focus, default 15."),
    ], req: ["action"]),
    toolDef("tutor", "Coach the user through steps they perform: pane + click-through spotlight on the target control; never clicks, types or reads secure values. Protected apps allowed (user acts). wait returns when the user advances or the expectation is met.", [
        "action": s(e: ["start", "update", "status", "wait", "next", "prev", "goto", "focus", "stop"]),
        "app": s("Name/bundle ID (start)."), "window": s("Window title substring."), "title": s(),
        "steps": ["type": "array", "items": obj(tutorStepProps.merging(["id": s()]) { a, _ in a }, req: ["title"]), "description": "start: 1-20"],
        "step": i("1-based: goto, update (default current)."), "step_patch": p("object", "update: partial step, same fields as steps items."),
        "timeout": n("wait: 1-120s, default 30."), "since_revision": i("wait: return once revision exceeds this."),
        "wait": n("start: seconds to wait if another tutor walkthrough is active, default 0."),
        "persist": b("Keep open after the client disconnects."),
    ], req: ["action"]),
]

let serverInstructions = "Read with get_app_state before act and use only its latest numbers, coordinates and capture_id; honor refusals, check structuredContent.effect, follow structuredContent.recovery and never replay uncertain effects. Never automate credentials. For authentication, even without an error, ask the user to complete the step directly, offer Tutor if they can see the Mac or pause. Never ask for secrets in chat. After confirmation check a non-sensitive result before continuing. Simulator and iPhone/iPad/Watch targets start GestureHub and refuse with its next_call. If coordination.waiting reports another session waiting, finish or release chains (act end:true) promptly."

// MARK: - Permissions and JSON-RPC dispatch

var askedForAccessibility = false, askedForScreenRecording = false
private func requestPerm(_ kind: Permission, asked: inout Bool, ok: () -> Bool, ask: () -> Void) -> Bool {
    if ok() { return true }; if !asked { asked = true; ask(); showPermissionGuide(kind) }; return false
}
func requestAccessibility() -> Bool {
    requestPerm(.accessibility, asked: &askedForAccessibility, ok: AXIsProcessTrusted) {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
    }
}
func requestScreenRecording() -> Bool {
    requestPerm(.screenRecording, asked: &askedForScreenRecording, ok: CGPreflightScreenCaptureAccess) { _ = CGRequestScreenCaptureAccess() }
}

let accessibilityHelp = "The accessibility API is not allowed. System Settings opened at Privacy & Security > Accessibility, with a panel below it that shows mac-cu. Tell the user to drag that icon into the list (or turn mac-cu on if it is in the list already), then try again. If it is still not allowed, the user quits mac-cu in the menu bar (the next call starts it again) and tries again."
let screenRecordingHelp = "No screenshot: Screen Recording is not allowed. System Settings opened at Privacy & Security > Screen & System Audio Recording, with a panel below it that shows mac-cu. Tell the user to drag that icon into the list (or turn mac-cu on if it is in the list already). macOS can ask to quit and reopen mac-cu: then the user quits it in the menu bar (the next call starts it again) and asks again."
func noScreenshot(_ other: String) -> String { requestScreenRecording() ? other : screenRecordingHelp }

/// Preserve progress, screenshots and diagnostics. Recovery never grants permission to execute input.
func withRecovery(_ result: [String: Any], reason: RecoveryReason) -> [String: Any] {
    var out = result, info = result.dict("structuredContent") ?? [:]
    let partial = info.str("effect") == ActionEffect.partial.rawValue
    let cause = partial ? reason.forPartialExecution() : reason
    let step = cause.instruction
    var recovery: [String: Any] = ["reason": cause.rawValue, "action": step.action, "resume_when": step.resume]
    if cause.protected { recovery["guidance"] = ["manual", "tutor", "defer"] }
    if cause == .accessibility { recovery["guidance"] = ["manual", "defer"] }
    info["recovery"] = recovery
    info["hint"] = step.hint
    out["structuredContent"] = info
    var content = result.dicts("content") ?? []
    if let first = content.first, first.str("type") == "text" {
        content[0]["text"] = step.hint + "\n" + (first.str("text") ?? "")
    } else {
        content.insert(["type": "text", "text": step.hint], at: 0)
    }
    out["content"] = content
    return out
}

func refusalResult(_ error: ToolError, next: SafeNextCall? = nil) -> [String: Any] {
    let result = withEffect(textResult(error.message, isError: true), .refused, next: error.stale ? next : nil)
    return withRecovery(result, reason: error.reason)
}

func callTool(_ name: String, _ args: [String: Any]) -> [String: Any] {
    let finish: ([String: Any]) -> [String: Any] = { result in
        guard let sid = currentSession?.activityID.uuidString else { return result }
        return withCoordinationNotices(result, sessionID: sid)
    }
    do {
        if ["get_app_state", "act"].contains(name), let target = args.str("app") {
            try checkProtectedTarget(name: target, bundleID: nil)
            if let handOff = gestureHubHandOff(target: target) { return finish(handOff) }
        }
        guard requestAccessibility() else { return finish(withRecovery(textResult(accessibilityHelp, isError: true), reason: .accessibility)) }
        switch name {
        case "get_app_state", "act":
            return finish(try desktopTool(name, args, screenshot: args.bool("screenshot") ?? false, guides: args.bool("guides") ?? false))
        case "browser":
            let readOnly = ["tabs", "page", "screenshot", "network", "response_body", "console", "cookies", "wait"]
            if let c = currentSession, desktopFocusBusy(owner: c), !readOnly.contains(args.str("action") ?? "") {
                throw ToolError("Desktop focus is held. End the foreground interaction before changing the browser.")
            }
            return finish(try browserTool(args))
        // Highlight-only: protected surfaces are labelled (protectedSurface), never blocked, and never operated.
        case "tutor": return finish(try tutorTool(args))
        default: throw ToolError("Unknown tool \(name).")
        }
    } catch let e as ToolError {
        if ["get_app_state", "act"].contains(name), e.reason.protected { CompanionBridge.shared.pulseProtected() }
        // A read-only follow-up only for a stale target of an ordinary background act; never for protected
        // targets, user denials, chains or receipt-gated foreground retries.
        let app = args.str("app") ?? "", actions = args.dicts("actions") ?? []
        let safe = e.stale && name == "act" && !app.isEmpty && args.bool("foreground") != true && args["receipt"] == nil && args["chain"] == nil
        let coords = actions.contains { ["click_at", "drag"].contains($0.str("type") ?? "") }
        return finish(refusalResult(e, next: safe ? .getAppState(app: app, screenshot: coords) : nil))
    } catch { return finish(refusalResult(ToolError("\(error)"))) }
}

func handle(_ req: [String: Any]) -> [String: Any]? {
    guard let method = req.str("method"), let id = req["id"] else { return nil }
    let params = req.dict("params") ?? [:]
    var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
    switch method {
    case "initialize":
        reply["result"] = ["protocolVersion": params.str("protocolVersion") ?? "2025-06-18",
                           "capabilities": ["tools": [:]], "serverInfo": ["name": "mac-cu", "version": bundleVersion],
                           "instructions": serverInstructions]
    case "tools/list": reply["result"] = ["tools": tools]
    case "tools/call": reply["result"] = callTool(params.str("name") ?? "", params.dict("arguments") ?? [:])
    case "ping": reply["result"] = [String: Any]()
    default: reply["error"] = ["code": -32601, "message": "Method not found: \(method)"]
    }
    return reply
}

// Chrome starts mac-cu as the native messaging host of the mac-cu extension, with the extension's origin.
if CommandLine.arguments.dropFirst().first?.hasPrefix("chrome-extension://") == true { runNativeHost() }

func arguments(after flag: String) -> ArraySlice<String>? {
    CommandLine.arguments.firstIndex(of: flag).map { CommandLine.arguments.dropFirst($0 + 1) }
}
let cliArgs = CommandLine.arguments
if let settings = arguments(after: "--mode") { runModeCommand(Array(settings)) }
if cliArgs.contains("--request-accessibility") { print(requestAccessibility() ? "The accessibility API is allowed." : accessibilityHelp); exit(0) }
if cliArgs.contains("--request-screen-recording") { print(requestScreenRecording() ? "Screen Recording is allowed." : screenRecordingHelp); exit(0) }
if CommandLine.arguments.contains("--check-screen-recording") { exit(CGPreflightScreenCaptureAccess() ? 0 : 1) }
if let r = arguments(after: "--approve"), let name = r.first { runApprovalDialog(name: name, bundleID: r.dropFirst().first) }
for p in [Permission.accessibility, .screenRecording] {
    if let paths = arguments(after: p.rawValue)?.map({ URL(fileURLWithPath: $0) }) { runPermissionGuide(p, app: paths.first, iconApp: paths.dropFirst().first) }
}
if cliArgs.contains("--daemon") || (getppid() == 1 && Bundle.main.bundleIdentifier == daemonBundleID) { runDaemon() }
if cliArgs.contains("--status") { runStatusCommand(json: cliArgs.contains("--json")) }
if cliArgs.contains("--quit-daemon") { runQuitDaemonCommand() }
if cliArgs.contains("--update") { runUpdateCommand() }
runClient()
