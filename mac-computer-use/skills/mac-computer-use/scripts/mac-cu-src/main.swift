// mac-cu: MCP stdio server (client -> `mac-cu --daemon` over daemon.sock).
import AppKit

let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
struct ToolError: Error { let message: String; init(_ message: String) { self.message = message } }
let bundledAllowList = (Bundle.main.resourceURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    .appendingPathComponent("always-allow.txt")
let savedAllowList = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/mac-cu/always-allow.txt")

// MARK: - App approval

func askUser(app name: String, bundleID: String?) -> String {
    let dialog = selfProcess(["--approve", name] + (bundleID.map { [$0] } ?? []))
    let done = DispatchSemaphore(value: 0)
    dialog.terminationHandler = { _ in done.signal() }
    guard (try? dialog.run()) != nil else { return "cancel" }
    if done.wait(timeout: .now() + 180) == .timedOut { dialog.terminate(); return "cancel" }
    return dialog.terminationReason == .exit ? ([0: "accept", 1: "decline", 2: "always"][dialog.terminationStatus] ?? "cancel") : "cancel"
}

func runApprovalDialog(name: String, bundleID: String?) -> Never {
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

func approve(_ name: String, bundleID: String?) throws {
    let keys = [name.lowercased()] + (bundleID.map { [$0.lowercased()] } ?? [])
    let approved = currentSession?.approvedApps ?? []
    if keys.contains(where: approved.contains) || !alwaysAllowed().isDisjoint(with: keys) { return }
    if let client = currentSession, desktopFocusBusy(owner: client) {
        throw ToolError("Desktop focus is held. End the foreground interaction before opening another app approval.")
    }
    switch askUser(app: name, bundleID: bundleID) {
    case "accept": currentSession?.approvedApps.formUnion(keys)
    case "always": currentSession?.approvedApps.formUnion(keys); saveAlwaysAllowed(name, bundleID: bundleID)
    case "decline": throw ToolError("The user did not allow mac-cu to use \"\(name)\". Do not try another way to use it.")
    default: throw ToolError("The user did not answer the approval request to use \"\(name)\" in 3 minutes. Do not try another way to use it. Tell the user. To allow the app without a request, the user can choose Always Allow in the dialog, or add \"\(name)\" to \(savedAllowList.path) (one app name or bundle ID per line).")
    }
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

private let shotP = b("Also return a picture of the window.")
private let guidesP = b("Measure: add @x,y w×h (screenshot pixels, from the top left; the same as click_at) to each tree line. With screenshot, also draw rulers, a 100 px grid and a numbered box around each element on the picture, and show the same boxes on the window for the user. Off by default (tokens).")
private let engines = ["apple_events", "extension", "devtools"]

let actionSchema = obj([
    "type": s(e: ["click", "set_value", "type_text", "press_key", "select_text", "scroll", "perform", "menu", "click_at", "drag", "wait"]),
    "element": i("Element number from the latest tree of this app."), "text": s("set_value, type_text, select_text."),
    "key": s("press_key: a key or combination, for example \"Return\", \"cmd+a\", \"shift+Tab\"."),
    "count": i("click, click_at: 2 for a double click."), "seconds": n("wait: up to 10."),
    "button": s("click, click_at: right shows the context menu.", e: ["left", "right"]),
    "direction": s("scroll.", e: ["up", "down", "left", "right"]), "pages": n("scroll: how far, in visible pages (default 1)."),
    "action": s("perform: an accessibility action shown in the tree, for example \"Increment\"."),
    "path": ["type": "array", "items": s(), "description": "menu: menu titles from the menu bar down, for example [\"File\", \"New\"]. Works while the app is in the background."],
    "x": n("click_at, drag: pixels from the left of the latest screenshot of this app."),
    "y": n("click_at, drag: pixels from the top of the latest screenshot of this app."),
    "to_x": n("drag: end point."), "to_y": n("drag: end point."),
], req: ["type"])

private let gestureFrames: [String: Any] = [
    "type": "array", "minItems": 2, "maxItems": 1201,
    "description": "gesture: up to three independent fingers. Times increase within 0...10 seconds after the call starts. Missing fingers remain held; moves interpolate at 60 Hz. Finish with every finger up. Coordinates are screen points; keep its orientation and hinge unchanged during the gesture.",
    "items": obj(["time": ["type": "number", "minimum": 0, "maximum": 10],
                  "touches": ["type": "array", "maxItems": 3, "items": obj([
                      "id": ["type": "integer", "minimum": 1, "maximum": 3],
                      "phase": s(e: ["down", "move", "up"]), "x": n(), "y": n(),
                  ], req: ["id", "phase", "x", "y"])]], req: ["time", "touches"]),
]

let tools: [[String: Any]] = [
    toolDef("get_app_state", "Read a Mac app’s front window or open status-item popover and its menu-bar status items as a numbered accessibility tree. Opens the app in the background when it does not run. Each line: number, role, \"title\", id/desc/value/placeholder, [actions], flags. Use the numbers with act. With screenshot, also returns a picture; click_at and drag use its pixels.", [
        "app": s("App name as shown in the Dock or menu bar (for example \"Calculator\" or \"계산기\"), or a bundle ID."),
        "chain": s("Optional active foreground chain ID. Reading does not extend its expiry."),
        "screenshot": shotP, "guides": guidesP,
    ], req: ["app"]),
    toolDef("act", "Run actions on a Mac app, in order, then return its new tree. The app stays in the background in auto mode until a verified retry requests foreground. Element numbers come from the latest get_app_state or act result for that app. click uses the accessibility press action when the element has one, else it selects the row of a list or table, else it sends mouse events. type_text sends key events to the focused element (\"\\n\" is Return); set_value replaces the whole text of an element. click_at and drag use screenshot pixels. Stops at the first action that fails.", [
        "app": s("Same app name as in get_app_state."), "actions": ["type": "array", "items": actionSchema],
        "foreground": b("In auto mode, first attempt one action in the background and read get_app_state. Retry only a safe, confirmed ineffective action with receipt, expected and observed. Background-only mode refuses foreground."),
        "receipt": s("Single-use receipt from the matching background act."),
        "expected": s("The observable effect expected from the background action."),
        "observed": s("The actual result of a subsequent get_app_state. Reconcile any uncertain external effect before retrying."),
        "chain": s("Use begin with an admitted foreground action, then pass the returned chain ID on each subsequent act. The hold expires after 30 seconds without input."),
        "end": b("Use true with the chain ID and no actions to release focus."), "screenshot": shotP, "guides": guidesP,
        "goal": s("What these actions are for, in a few words (for example \"12×12를 계산한다\"). Optional. mac-cu shows it on the window when the user's show mode is steps; it does not change the actions or the result."),
        "verify": p("object", "Check the result without the tree: {\"questions\": {...as in decide}, \"source\": \"tree\" (default) or \"picture\", \"text\"?: the goal}. The result is \"No change\" when the window is the same as before (no model call), else the front element and one line for each answer of OpenAI Decisions: uncalibrated probabilities requiring inspection. A short tree, an unknown answer, too many buttons or a failed call give the tree too."),
    ], req: ["app"]),
    toolDef("browser", "Work with web pages through JavaScript in the page. engine apple_events (default): the user's own browser with its logins (Chrome, other Chromium browsers, Safari); the browser must allow JavaScript from Apple Events; JavaScript runs without await. engine extension: the user's own Chrome with its logins, through the mac-cu Chrome extension (installed once); like devtools, and Chrome shows a debugging bar on the tab. engine devtools: a separate Chrome with its own profile that mac-cu starts. extension and devtools add network records, response bodies, console, all cookies, page screenshots, await, and real mouse and key input for click, fill and key. Actions: tabs, open, navigate, select_tab, close_tab, back, forward, reload, page (numbered elements and text), click and fill (numbers from page), key, wait, js, screenshot, network, response_body, console, cookies, quit (devtools only).", [
        "action": s(e: ["tabs", "open", "navigate", "select_tab", "close_tab", "back", "forward", "reload", "page", "click", "fill", "key", "wait", "js", "screenshot", "network", "response_body", "console", "cookies", "quit"]),
        "engine": s(e: engines), "url": s("open, navigate."), "text": s("fill."),
        "browser": s("apple_events: the browser app (default \"Google Chrome\"), for example \"Safari\"."),
        "tab": s("select_tab, close_tab: the id from the tabs action."), "element": i("click, fill: the number from the latest page action."),
        "key": s("key (extension, devtools): a key or combination, for example \"Enter\", \"Tab\", \"ArrowDown\", \"shift+Tab\", \"cmd+a\"."),
        "code": s("js: a JavaScript expression; its value is returned as JSON."),
        "selector": s("wait: also wait for this CSS selector."), "seconds": n("wait: the longest wait (default 10, up to 30)."),
        "text_limit": i("page: the most characters of page text (default 4000)."), "filter": s("network: only URLs that contain this text."),
        "limit": i("network, console: the most lines (default 50)."),
        "request_id": s("response_body: the id from the network action (devtools, extension)."),
        "verify": p("object", "open, navigate, select_tab, back, forward, reload, click, fill, key: check the page after the action without reading it, as act verify: {\"questions\": {...as in decide}, \"source\": \"tree\" (default: the page's elements and text) or \"picture\", \"text\"?: the goal}. \"No change\" when the page is the same as before, else one line for each answer of OpenAI Decisions. An unknown answer or a failed call gives the page too."),
    ], req: ["action"]),
    toolDef("device", "Physical iPhone, iPad and Apple Watch. Operate apps with the signed MacPilot Runner over XCTest UI automation (XCUIApplication): allow the device UUID in this MCP connection, call xctestStart with an optional foreground app bundle ID (USB iPhone/iPad or paired watchOS), poll xctestStatus until ready, then use xctestActivate, xctestDescribe, xctestWait, xctestTap, xctestType or xctestPing, and end with xctestStop. Omitting app runs transport checks only. screenshot captures one still frame on iPhone, iPad (portrait or landscape) and Apple Watch without starting screen sharing, and is allowed while locked. For sensor fixtures, allow the device and call sensor_replay. On portrait iPhone and Apple Watch, coordinate tap/swipe (and iPhone US-layout key/type/button) are also available over CoreDevice HID without using the Mac's mouse, keyboard or windows; iPad input uses XCTest actions. Input is refused while the device requires a passcode: unlock it yourself, mac-cu never enters one. Run list first and select a single device by its UUID identifier, never by name. mac-cu never opens or uses Xcode Device Hub. If CoreDevice cannot be used in process, screenshots and lock checks fall back to devicectl (slower) and list says so.", [
        "action": s(e: ["list", "allow", "release", "screenshot", "tap", "swipe", "key", "type", "button"] + PhysicalXCTestSession.actions.sorted()),
        "app": s("xctestStart: optional target bundle ID. Only xctestActivate requests app launch or activation."),
        "target": s("xctestWait, xctestType and xctestTap: exact accessibility identifier."),
        "label": s("xctestWait, xctestType and xctestTap: exact accessibility label, mutually exclusive with target. Requires an updated runner."),
        "device": s("Physical device UUID from list; required except list and release."),
        "x": n(), "y": n(), "to_x": n(), "to_y": n(), "seconds": n(), "text": s(), "key": s(),
        "button": s(e: ["home", "lock", "side", "volumeUp", "volumeDown"]),
    ], req: ["action"]),
    toolDef("simulator", "Operate a booted iOS Simulator (Xcode 27 or later) with HID events, in the background: tap, swipe, gesture, type, key, button, paste, screenshot, list (with the agent session that uses each device), and read its screen: describe gives the front app's accessibility elements (role, label, id, value, center), wait waits for an element to appear, and tap with target taps the element named by a label or id. x and y are points: the pixels of the screenshot action. type sends keys as a hardware keyboard: US characters, or Hangul as two-set keys when the simulator's keyboard is Korean; it refuses text that the current keyboard cannot type. paste puts any text on the pasteboard and uses the native three-finger editing menu when available, otherwise cmd+V; if iOS asks to allow the paste, take a screenshot and tap the Allow Paste button (mac-cu puts the user's Mac pasteboard back after it). hinge folds a foldable device (iPhone Duo) continuously to degrees or a state (with neither, it only reads). A result can end with a Notice line: another agent session holds the device you sent input to, or waits for one you hold; do what it says (sim-pilot request, release or decline). rotate delivers an orientation request. Setters return after safe local delivery/motion, with structured confirmationPending when guest state is not yet observed. Read hinge or screenshot/describe to verify actual state. views gives the app's UIView hierarchy with frames, hidden, alpha and Auto Layout constraints, as Xcode's view debugger reads it (lldb attaches and stops the app for about 20 seconds; query narrows it to views whose class, id or label contains it). gesture replays frames of up to three independent fingers as real touchscreen HID reports: each frame has time and touches (id, phase down/move/up, x, y). Use it for multi-tap, long-press drag, pinch, rotation and compound gestures. window opens a borderless live device window with an opaque LCD, drag/status capsule and device menu (focus mode, size, minimize, close), bottom Home/Rotate/Fold/Capture controls and side tools. Preview opacity does not dim it. For the user to watch and use: clicks, drags, keys and scrolling in it reach the simulator. Colored numbered fingers follow sent touches and fade on lift (viewer only). It activates and focuses the window, follows folds and turns; close: true closes it.", [
        "action": s(e: ["list", "screenshot", "describe", "wait", "tap", "swipe", "gesture", "type", "key", "button", "paste", "hinge", "rotate", "views", "press", "crown", "window"]),
        "frames": gestureFrames, "text": s("type, paste."), "button": s(e: ["home", "lock", "side", "siri"]),
        "amount": n("crown (Apple Watch): how far to turn the Digital Crown, about points of scrolling; positive scrolls down, negative up (default 60)."),
        "app": s("views: bundle id of the app (default: the front app)."), "close": b("window: close the window instead of opening it."),
        "degrees": n("hinge: 0 (closed: the cover screen) to 180 (open flat: the inner screen)."),
        "state": s("hinge: closed is 0°, open is 180°.", e: ["closed", "open"]),
        "orientation": s("rotate.", e: ["portrait", "landscape-left", "landscape-right", "upside-down"]),
        "device": s("Name or UDID of a booted simulator (from list). Not needed when only one is booted."),
        "query": s("describe: only the elements whose label, id or value is or contains this. views: only the views (and their subviews) whose class, id or label contains this."),
        "target": s("wait, tap, press: a label, id or value of an element (exact first, then contains). tap uses it when x and y are not given; press uses the accessibility press action instead of a touch."),
        "timeout": n("wait (default 10), tap with target (default 5): seconds to wait for the element, at most 60."),
        "x": n("tap, swipe: points from the left (pixels of the screenshot)."), "y": n("tap, swipe: points from the top."),
        "to_x": n("swipe: end point."), "to_y": n("swipe: end point."),
        "seconds": n("tap, button: how long to hold (long press); swipe: duration (default 0.3)."),
        "key": s("key: a key or combination, for example \"Return\", \"cmd+a\", \"shift+Tab\", \"cmd+l\"."),
        "guides": b("screenshot: Measure. Draw rulers, a 100 px grid and a numbered box around each element of the front app on the picture, and list those elements with their numbers, centers and sizes (points = pixels). Off by default (tokens)."),
    ], req: ["action"]),
    toolDef("sensor_replay", "Stage a sensor timeline in a test app that links MacPilotSensorReplay. Returns the fixture UUID after readback. The app chooses when to play. For physical devices, first allow the device in this connection.", [
        "platform": s(e: ["device", "simulator"]), "device": s("Exact CoreDevice UUID or booted simulator UDID."),
        "app": s("Bundle identifier of the instrumented app."), "fixture": s("Absolute local path of the version 1 sensor replay JSON file."),
    ], req: ["platform", "device", "app", "fixture"]),
    toolDef("webinspector", "The Web Inspector of WKWebView and Safari pages in booted iOS Simulators and USB devices, without Safari: list the pages, then run JavaScript, see console messages, network requests (with the cache source and +KA-TGT), cookies, a picture of the viewport, or send raw WebKit Inspector protocol commands. Select a page with page (a ref from list, or part of its title or URL), and device or app if needed. Token headers, cookie values and token query values are hidden unless asked. On a simulator, a call can wait up to 12 seconds for its Web Inspector to start again.", [
        "action": s(e: ["list", "eval", "navigate", "reload", "screenshot", "console", "network", "cookies", "watch", "send"]),
        "page": s("All actions except list: a ref from list, or part of the page title or URL."),
        "device": s("Part of the simulator or device name or UDID."), "app": s("Part of the app name, bundle ID or PID."),
        "code": s("eval: JavaScript; a string result as it is, others as JSON."), "await": b("eval: wait for a Promise result."),
        "url": s("navigate: the URL. console, network, watch: go to this URL when the collection starts."),
        "reload": b("console, network, watch: reload when the collection starts."),
        "seconds": n("console, network, watch: how long to collect (default 5, up to 60)."),
        "no_cache": b("console, network, watch: turn off the web view's resource cache while collecting."),
        "headers": b("network: request (>) and response (<) headers."),
        "bodies": b("network: the first 500 characters of XHR and Fetch response bodies (can hold personal data)."),
        "name": s("cookies: only cookies whose name contains this."), "values": b("cookies: show the values."),
        "domain": s("watch: a protocol domain whose events to collect, for example \"DOM\", \"Page\"."),
        "method": s("send: a protocol method, for example \"DOM.getDocument\"."),
        "params": p("object", "send: the parameters of method."), "timeout": n("Seconds to wait for each protocol answer (default 15)."),
    ], req: ["action"]),
    toolDef("decide", "Ask OpenAI Decisions questions about an app's front window, page, or text. Predicate answers provide probabilities; choice and score provide values and confidence. These are uncalibrated and require inspection. Window or page evidence is sent to OpenAI. Use predicate, choice (choices: value and description), or score (levels: label and description).", [
        "questions": p("object", "Questions by an id you choose, for example {\"error\": {\"type\": \"predicate\", \"instructions\": \"Is an error dialog shown?\"}, \"screen\": {\"type\": \"choice\", \"instructions\": \"Which screen?\", \"choices\": [{\"value\": \"login\", \"description\": \"The login form\"}, {\"value\": \"home\", \"description\": \"The home screen\"}]}}."),
        "app": s("Decide about this app's front window (same name as in get_app_state)."),
        "page": s("Decide about the current tab of this browser engine instead (its elements and text, or a screenshot); also with pick.", e: engines),
        "browser": s("page apple_events: the browser app (default \"Google Chrome\")."),
        "source": s("With app: send the accessibility tree as text without buttons (tree, the default), or a screenshot (picture: for content that the tree does not show, or to check buttons).", e: ["picture", "tree"]),
        "text": s("Text to decide about, or context for the picture."), "model": s("Model name (gpt-6-luna)."),
        "pick": s("With app or page, instead of questions: a goal (\"저장하지 않고 닫는다\"). Returns the element of the window or page to use next, \"none\", or \"unknown\" with the tree or page. Its element numbers are valid for act (app) or browser click and fill (page)."),
    ]),
]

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
    } catch let e as ToolError { return textResult(e.message, isError: true) }
      catch { return textResult("\(error)", isError: true) }
}

func handle(_ req: [String: Any]) -> [String: Any]? {
    guard let method = req.str("method"), let id = req["id"] else { return nil }
    let params = req.dict("params") ?? [:]
    var reply: [String: Any] = ["jsonrpc": "2.0", "id": id]
    switch method {
    case "initialize":
        reply["result"] = ["protocolVersion": params.str("protocolVersion") ?? "2025-06-18",
                           "capabilities": ["tools": [:]], "serverInfo": ["name": "mac-cu", "version": bundleVersion]]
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
