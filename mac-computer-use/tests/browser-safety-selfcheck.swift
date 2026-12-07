// Build with swiftc -parse-as-library Browser.swift Support.swift browser-safety-selfcheck.swift.
// No browser, daemon, native host or GUI is started.
import AppKit
import JavaScriptCore

private struct Failure: Error, CustomStringConvertible { let description: String }
private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(description: message) }
}
private func refused(_ message: String, _ operation: () throws -> Void) throws {
    do { try operation() } catch let error as ToolError {
        try require(error.message.contains(message), "Unexpected refusal: \(error.message)")
        return
    }
    throw Failure(description: "Expected refusal containing \(message)")
}

// Execute the production JavaScript on a deterministic DOM and record the CDP input boundary.
private final class Fixture: CDPEngine {
    private let js = JSContext()!
    var events: [String] = [], hover = ""
    var lastPage: [String: Any] = [:]

    override func evaluate(_ expression: String) throws -> Any? {
        let value = js.evaluateScript(expression)
        if let error = js.exception { throw Failure(description: error.toString()) }
        let result = value?.toObject()
        if let page = result as? [String: Any], page["elements"] != nil { lastPage = page }
        return result
    }
    override func cdp(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        guard method == "Input.dispatchMouseEvent", let event = params.str("type") else {
            throw Failure(description: "Unexpected CDP method \(method)")
        }
        events.append(event)
        if event == "mouseMoved" { _ = try evaluate(hover) }
        return [:]
    }
    func load() throws {
        _ = try evaluate("""
            const window = globalThis, crypto = {getRandomValues: a => a.fill(9)};
            const location = {href:'fixture'}, innerHeight = 100, innerWidth = 100;
            const document = {visibilityState:'visible', title:'fixture', readyState:'complete', body:{innerText:'body'},
              querySelectorAll: sel => sel === '[data-mcu]' ? [] : nodes,
              elementFromPoint: (x,y) => x === 5 && y === 5 ? hit : null};
            const getComputedStyle = el => ({visibility: el.hidden ? 'hidden' : 'visible', display:'block'});
            let clicks = 0;
            const nodes = Array.from({length:504}, (_, i) => ({
              ownerDocument:document, tagName:'BUTTON', innerText:'node' + i, isConnected:true,
              left:i === 503 || i === 2 ? 0 : 200, width:10, attrs:{},
              getBoundingClientRect() { return {left:this.left, right:this.left+this.width, top:0, bottom:10, width:this.width, height:10}; },
              getAttribute(k) { return this.attrs[k]; }, setAttribute(k,v) { this.attrs[k] = String(v); },
              removeAttribute(k) { delete this.attrs[k]; }, matches() { return false; },
              contains(n) { return n === child; }, checkVisibility() { return !this.hidden; },
              scrollIntoView() {}, focus() {}, click() { clicks++; }
            }));
            const child = {}, overlay = {tagName:'ASIDE', id:'overlay', getAttribute:()=>'', contains:()=>true};
            let hit = nodes[2];
            void 0;
            """)
    }
}

@main private struct BrowserSafetySelfcheck {
    static func main() throws {
        let f = Fixture(appName: "fixture")
        try f.load()
        let page = try readPage(f)
        let indices = page.elements.compactMap { line -> Int? in
            guard let start = line.range(of: "\"node") else { return nil }
            return Int(line[start.upperBound...].prefix(while: \.isNumber))
        }
        try require(indices == Array(0...498) + [503], "Late viewport element lost or output left DOM order")
        try require(f.lastPage.int("total") == 504 && f.lastPage.bool("truncated") == true, "Missing cut metadata")
        try require(page.text.hasSuffix("The page elements were cut at 500.\n\nText:\nbody"), "Missing cut notice or Text delimiter")
        try require(pageForDecide(page.text).contains("2 Button \"node2\""), "Decision page lost role formatting")

        func clickRefusal(_ setup: String, _ reason: String, afterMove: String = "", expected: [String] = []) throws {
            f.events.removeAll(); f.hover = afterMove
            _ = try f.evaluate(setup)
            try refused(reason) { _ = try f.click(2) }
            try require(f.events == expected, "Input dispatched for \(reason): \(f.events)")
        }
        try clickRefusal("hit = overlay; void 0", "aside#overlay")
        try clickRefusal("hit = nodes[2]; void 0", "aside#overlay", afterMove: "hit = overlay; void 0", expected: ["mouseMoved"])
        try clickRefusal("nodes[2].hidden = true", "hidden")
        try clickRefusal("nodes[2].hidden = false; nodes[2].width = 0", "no size")
        try clickRefusal("nodes[2].width = 10; nodes[2].isConnected = false", "No element")
        try clickRefusal("nodes[2].isConnected = true; document.visibilityState = 'hidden'; hit = overlay; void 0", "aside#overlay")
        try clickRefusal("hit = child; nodes[2].focus = () => { hit = overlay; }; void 0", "aside#overlay")
        _ = try f.evaluate("nodes[2].focus = () => {}; void 0")
        try require(try f.evaluate("clicks") as? Int == 0, "Hidden fallback clicked through an obstruction")
        _ = try f.evaluate("hit = child; void 0"); _ = try f.click(2)
        try require(f.events.isEmpty && (try? f.evaluate("clicks") as? Int) == 1, "Hidden fallback failed")
        _ = try f.evaluate("document.visibilityState = 'visible'"); _ = try f.click(2)
        try require(f.events == ["mouseMoved", "mousePressed", "mouseReleased"], "Descendant hit failed")
        _ = try f.evaluate("nodes.splice(500); void 0")
        let exact = try readPage(f)
        try require(exact.elements.count == 500 && !exact.text.contains("were cut"), "False cut notice at 500")

        for host in ["localhost", "127.0.0.1", "[::1]"] { _ = try ownedDebuggerURL("ws://\(host):49152/test", port: 49152) }
        for address in ["ws://example.org:49152/x", "ws://localhost.example:49152/x", "ws://localhost:9222/x",
                        "ws://127.0.0.1@other:49152/x", "ws://user@localhost:49152/x", "http://localhost:49152/x"] {
            try refused("loopback") { _ = try ownedDebuggerURL(address, port: 49152) }
        }
        let pages = [["targetId": "other"], ["targetId": "selected"]]
        try require(try selectedDevToolsPage("selected", in: pages).str("targetId") == "selected", "Wrong target")
        for id in [nil, "closed"] { try refused("tabs, open, or select_tab") { _ = try selectedDevToolsPage(id, in: pages) } }
        try validateChromeSocketPath(URL(fileURLWithPath: "/" + String(repeating: "a", count: 98)))
        try refused("100 bytes") { try validateChromeSocketPath(URL(fileURLWithPath: "/" + String(repeating: "가", count: 33))) }
        print("PASS browser page ranking and cut notice, click dispatch, owned URLs, target selection, socket byte limit")
    }
}

// Link the production Browser.swift without the application entry point or its UI dependencies.
struct ToolError: Error { let message: String; init(_ message: String) { self.message = message } }
let supportFolder = FileManager.default.temporaryDirectory
struct Session { let app: NSRunningApplication; var name: String { "fixture" }; let activityID = UUID() }
let currentSession: Session? = nil
var sessions: [pid_t: Session] = [:]
func session(for name: String) throws -> Session { throw Failure(description: "Unexpected app lookup") }
func frontWindow(of session: Session) -> AXUIElement? { nil }
func capture(session: Session, window: AXUIElement) -> String? { nil }
func string(_ el: AXUIElement, _ name: String) -> String? { nil }
func approve(_ name: String, bundleID: String?) throws { throw Failure(description: "Unexpected approval") }
func frontmostPID() -> pid_t? { nil }
func shell(_ path: String, _ args: [String], timeout: Double) -> (status: Int32, output: String) { (-1, "") }
func jpegBase64(_ image: CGImage, size: CGSize) throws -> String { throw Failure(description: "Unexpected image") }
func noScreenshot(_ message: String) -> String { message }
struct DecisionServiceError: Error { let message: String }
struct DecideAnswer { let line: String, sure: Bool }
func decideQuestions(_ value: Any?) throws -> [String: Any] { [:] }
func windowState(source: String, intro: String, slim: Bool, tree: () throws -> String, picture: () throws -> String?,
                 text: String?) throws -> (state: String, zone: String, lossy: Bool) { throw Failure(description: "Unexpected window") }
func askDecide(questions: [String: Any], state: String, zone: String, lossy: Bool, model: String?) throws -> [DecideAnswer] {
    throw Failure(description: "Unexpected decision request")
}
