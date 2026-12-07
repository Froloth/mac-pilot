// mac-cu: MCP stdio server (client -> `mac-cu --daemon` over daemon.sock).
import AppKit

let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
struct ToolError: Error {
    let message: String
    /// The target or capture the caller observed is out of date; nothing was dispatched.
    var stale = false
    init(_ message: String, stale: Bool = false) { self.message = message; self.stale = stale }
}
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

private let brokerSigningAvailable = KCSecretBrokerClient.isSelfAppleSigned()

func approve(_ name: String, bundleID: String?) throws {
    try checkProtectedTarget(name: name, bundleID: bundleID)
    let client = currentSession
    try approveApp(name, bundleID: bundleID, session: client, sessionLabel: client?.approvalLabel ?? "mac-cu", broker: {
        guard client != nil else { return (nil, nil) }
        guard brokerSigningAvailable else {
            return (nil, "Remote approval is disabled because this mac-cu build is ad-hoc signed or lacks a valid Apple signature.")
        }
        return (KCSecretBrokerClient(), nil)
    }, allowed: alwaysAllowed, save: { saveAlwaysAllowed(name, bundleID: bundleID) },
       focusBusy: { client.map { desktopFocusBusy(owner: $0) } ?? false },
       askLocal: { askUser(app: name, bundleID: bundleID, cancellation: $0) })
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

private let gestureFrames: [String: Any] = [
    "type": "array", "minItems": 2, "maxItems": 1201,
    "description": "gesture: increasing seconds; omitted fingers stay down, lift all at end",
    "items": obj(["time": ["type": "number", "minimum": 0, "maximum": 10],
                  "touches": ["type": "array", "maxItems": 3, "items": obj([
                      "id": ["type": "integer", "minimum": 1, "maximum": 3],
                      "phase": s(e: ["down", "move", "up"]), "x": n(), "y": n(),
                  ], req: ["id", "phase", "x", "y"])]], req: ["time", "touches"]),
]

let tools: [[String: Any]] = [
    toolDef("get_app_state", "Mac accessibility: read approved window, popover and status items before act; honor denial. Use latest AX numbers or top-left screenshot pixels.", [
        "app": s("Name/bundle ID."), "chain": s("Focus ID; reads do not renew."),
        "screenshot": b(), "guides": guidesP, "query": s(),
    ], req: ["app"]),
    toolDef("act", "Mac AX/mouse/keyboard: ordered actions stop on failure. Auto foreground retry requires one safe, confirmed ineffective background action, get_app_state readback and matching single-use receipt; background-only refuses.", [
        "app": s(), "actions": ["type": "array", "items": actionSchema], "tree": treeP,
        "foreground": b(), "receipt": s(),
        "expected": s(), "observed": s("Reconcile uncertain effects first."),
        "chain": s("begin, then returned ID; idle expiry 30s."), "end": b("Release chain without actions."),
        "screenshot": b(), "guides": guidesP, "goal": s(),
        "verify": p("object", "Sends evidence to OpenAI: {questions,source?:tree|picture,text?}."),
    ], req: ["app"]),
    toolDef("browser", "Browser DOM/JS: tabs → page → click/fill by number. Default apple_events needs JavaScript from Apple Events enabled; extension uses signed-in Chrome, devtools a separate profile; both add await, key and network.", [
        "action": s(e: ["tabs", "open", "navigate", "select_tab", "close_tab", "back", "forward", "reload", "page", "click", "fill", "key", "wait", "js", "screenshot", "network", "response_body", "console", "cookies", "quit"]),
        "engine": s(e: engines), "url": s(), "text": s(), "browser": s(),
        "tab": s(), "element": i(), "key": s(), "code": s(), "selector": s(),
        "seconds": n("wait: 10s, max 30."), "text_limit": i("page: 4000 chars default"),
        "filter": s("network URL substring"), "limit": i(),
        "request_id": s("network ID"), "verify": p("object", "Navigation/input: as act.verify."),
        "read": b("click/fill/key/navigate/select_tab: include page delta."), "tree": treeP,
    ], req: ["action"]),
    toolDef("device", "Physical iPhone/iPad/Watch XCTest: list UUID → allow per connection → xctestStart → poll xctestStatus until ready → operate → xctestStop. Passcode-locked: input refused, screenshots allowed; user unlocks, mac-cu never enters passcodes.", [
        "action": s(e: ["list", "allow", "release", "screenshot", "tap", "swipe", "key", "type", "button"] + PhysicalXCTestSession.actions.sorted()),
        "app": s("xctestStart: bundle ID or transport only."),
        "target": s(), "label": s("Exact label or target ID, not both"),
        "device": s("UUID required except list/release."),
        "x": n(), "y": n(), "to_x": n(), "to_y": n(), "seconds": n(), "text": s(), "key": s(),
        "button": s(e: ["home", "lock", "side", "volumeUp", "volumeDown"]),
    ], req: ["action"]),
    toolDef("simulator", "iOS Simulator HID/AX: list → describe → input in screen points. Honor ownership notices; verify pending hinge/rotate via hinge or screenshot.", [
        "action": s(e: ["list", "screenshot", "describe", "wait", "tap", "swipe", "gesture", "type", "key", "button", "paste", "hinge", "rotate", "views", "press", "crown", "window"]),
        "frames": gestureFrames, "text": s("paste may require Allow Paste."), "button": s(e: ["home", "lock", "side", "siri"]),
        "amount": n("crown: +down."), "app": s("views: bundle ID (legacy unavailable; use LCD 3D 뷰 검사)."),
        "close": b(), "degrees": n("hinge: 0–180."), "state": s(e: ["closed", "open"]),
        "orientation": s(e: ["portrait", "landscape-left", "landscape-right", "upside-down"]),
        "device": s("Booted name/UDID."), "query": s(),
        "target": s("wait/tap/press: label, ID or value."), "timeout": n("wait 10s, targeted tap 5s, max 60s."),
        "x": n(), "y": n(), "to_x": n(), "to_y": n(), "seconds": n(),
        "key": s(), "guides": guidesP, "tree": treeP,
        "describe": b("tap/swipe/type/press/button/key: include AX delta (~250ms after input)."),
    ], req: ["action"]),
    toolDef("sensor_replay", "Sensor replay: allow physical UUID first, stage v1 JSON in MacPilotSensorReplay app. App controls playback.", [
        "platform": s(e: ["device", "simulator"]), "device": s(),
        "app": s(), "fixture": s("Absolute path."),
    ], req: ["platform", "device", "app", "fixture"]),
    toolDef("webinspector", "WKWebView/Safari Web Inspector, Simulator/USB: list → select page → inspect. Redacts token headers and URL tokens; cookie values opt-in.", [
        "action": s(e: ["list", "eval", "navigate", "reload", "screenshot", "console", "network", "cookies", "watch", "send"]),
        "page": s("List ref or partial title/URL."), "device": s(), "app": s(), "code": s(), "await": b(),
        "url": s(), "reload": b(), "seconds": n("Collect 5s, max 60."), "no_cache": b(),
        "headers": b(), "bodies": b("network: 500 chars, may expose personal data."),
        "name": s(), "values": b(), "domain": s(), "method": s(),
        "params": p("object"), "timeout": n("Protocol seconds, default 15."),
    ], req: ["action"]),
    toolDef("decide", "OpenAI Decisions sends app/page/text evidence to OpenAI. Inspect uncalibrated answers before acting.", [
        "questions": p("object", "By ID: {type,instructions,choices?:[{value,description}],levels?:[{label,description}]}; type predicate/choice/score."),
        "app": s(), "page": s(e: engines), "browser": s(), "source": s(e: ["picture", "tree"]),
        "text": s(), "model": s(), "pick": s("Goal instead of questions: element/none/unknown"),
    ]),
]

let serverInstructions = "Read with get_app_state before act and use only its latest numbers, coordinates and capture_id; honor refusals, check structuredContent.effect, never automate credentials."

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

func callTool(_ name: String, _ args: [String: Any]) -> [String: Any] {
    do {
        switch name {
        case "sensor_replay": return try stageSensorReplay(args)
        case "device": return try physicalAgentDeviceTool(args)
        case "simulator": return try simulatorTool(args)
        case "webinspector": return try webInspectorTool(args)
        default: break
        }
        if ["get_app_state", "act", "decide"].contains(name), let target = args.str("app") {
            try checkProtectedTarget(name: target, bundleID: nil)
        }
        guard requestAccessibility() else { return textResult(accessibilityHelp, isError: true) }
        switch name {
        case "get_app_state", "act":
            return try desktopTool(name, args, screenshot: args.bool("screenshot") ?? false, guides: args.bool("guides") ?? false)
        case "browser":
            let readOnly = ["tabs", "page", "screenshot", "network", "response_body", "console", "cookies", "wait"]
            if let c = currentSession, desktopFocusBusy(owner: c), !readOnly.contains(args.str("action") ?? "") {
                throw ToolError("Desktop focus is held. End the foreground interaction before changing the browser.")
            }
            return try browserTool(args)
        case "decide": return try decideTool(args)
        default: throw ToolError("Unknown tool \(name).")
        }
    } catch let e as ToolError {
        // A read-only follow-up only for a stale target of an ordinary background act; never for protected
        // targets, user denials, chains or receipt-gated foreground retries.
        let app = args.str("app") ?? "", actions = args.dicts("actions") ?? []
        let safe = e.stale && name == "act" && !app.isEmpty && args.bool("foreground") != true && args["receipt"] == nil && args["chain"] == nil
        let coords = actions.contains { ["click_at", "drag"].contains($0.str("type") ?? "") }
        return withEffect(textResult(e.message, isError: true), .refused, hint: e.stale ? staleHint : nil,
                          next: safe ? .getAppState(app: app, screenshot: coords) : nil)
    } catch { return withEffect(textResult("\(error)", isError: true), .refused) }
}
let staleHint = "Read the window again with get_app_state and use its current numbers, capture_id and coordinates."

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
if let r = arguments(after: "--pick-request"), r.count >= 2 { printPickRequest(treeFile: r[r.startIndex], goal: r[r.startIndex + 1]) }
if let r = arguments(after: "--approve"), let name = r.first { runApprovalDialog(name: name, bundleID: r.dropFirst().first) }
for p in [Permission.accessibility, .screenRecording] {
    if let paths = arguments(after: p.rawValue)?.map({ URL(fileURLWithPath: $0) }) { runPermissionGuide(p, app: paths.first, iconApp: paths.dropFirst().first) }
}
if cliArgs.contains("--daemon") || (getppid() == 1 && Bundle.main.bundleIdentifier == daemonBundleID) { runDaemon() }
if cliArgs.contains("--quit-daemon") { runQuitDaemonCommand() }
if cliArgs.contains("--update") { runUpdateCommand() }
runClient()
