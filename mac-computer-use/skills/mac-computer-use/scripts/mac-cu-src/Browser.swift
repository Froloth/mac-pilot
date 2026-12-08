// Browser tool: apple_events (user's browser), devtools (separate Chrome via CDP),
// extension (user's Chrome via native messaging + CDP), and shared Unix socket helpers.
import AppKit

private let extensionSockets = supportFolder.appendingPathComponent("chrome-sockets")
let extensionFolder = supportFolder.appendingPathComponent("chrome-extension")

class BrowserEngine {
    let appName: String
    var pid: pid_t? { nil }
    init(appName: String) { self.appName = appName }
    func evaluate(_ expression: String) throws -> Any? { fatalError() }
    func screenshot() throws -> String? { nil }
    func tabs() throws -> String { fatalError() }
    func nav(_ action: String, _ arg: String) throws { fatalError() }
    func network(filter: String?, limit: Int) throws -> String { fatalError() }
    func console(limit: Int) throws -> String { fatalError() }
    func cookies() throws -> String { fatalError() }
    func click(_ index: Int) throws -> String { json(try evaluate(elementScript(index, "el.focus(); el.click(); return 'clicked';"))) }
    func fill(_ index: Int, _ text: String) throws -> String { json(try evaluate(fillScript(index, text))) }
    func press(_ combination: String) throws -> String { throw ToolError("key needs engine extension or devtools. With apple_events, use act press_key on the browser window.") }
    func responseBody(_ requestID: String) throws -> String { throw ToolError("response_body needs \"engine\": \"extension\" (the user's Chrome) or \"devtools\" (a separate Chrome that mac-cu starts).") }
    func quit() throws { throw ToolError("quit is for the devtools engine. mac-cu does not close the user's browser.") }
}

private func listing(_ header: String, _ lines: [String]) -> String { header + "\n" + (lines.isEmpty ? "none" : lines.joined(separator: "\n")) }
private func tabList(_ tabs: [[String: Any]], current: ([String: Any]) -> Bool, empty: String? = "No open tabs.") -> String {
    let lines = tabs.map { "\($0["id"] ?? "")\(current($0) ? " *" : "") \($0["title"] ?? "") — \($0["url"] ?? "")" }
    return lines.isEmpty && empty != nil ? empty! : "Tabs (id, * = the tab mac-cu works on):\n" + lines.joined(separator: "\n")
}
private func writeJSONLine(_ fd: Int32, _ obj: [String: Any]) -> Bool { encodeJSON(obj).map { writeAll(fd, $0 + Data([0x0a])) } ?? false }

// MARK: - CDP base

private let cdpKeys: [String: (String, Int)] = [
    "enter": ("Enter", 13), "return": ("Enter", 13), "tab": ("Tab", 9), "escape": ("Escape", 27), "esc": ("Escape", 27),
    "backspace": ("Backspace", 8), "delete": ("Delete", 46), "space": ("Space", 32), "up": ("ArrowUp", 38), "down": ("ArrowDown", 40),
    "left": ("ArrowLeft", 37), "right": ("ArrowRight", 39), "pageup": ("PageUp", 33), "pagedown": ("PageDown", 34), "home": ("Home", 36), "end": ("End", 35),
]

class CDPEngine: BrowserEngine {
    func cdp(_ method: String, _ params: [String: Any]) throws -> [String: Any] { fatalError() }
    func records() throws -> (requests: [[String: Any]], console: [String]) { ([], []) }
    override func evaluate(_ expression: String) throws -> Any? {
        let r = try cdp("Runtime.evaluate", ["expression": expression, "returnByValue": true, "awaitPromise": true, "replMode": true, "userGesture": true])
        if let d = r.dict("exceptionDetails") { throw ToolError("JavaScript error: \(d.dict("exception")?["description"] ?? d["text"] ?? "")") }
        return r.dict("result")?["value"]
    }
    override func screenshot() throws -> String? {
        let dpr = (try? evaluate("window.devicePixelRatio")) as? Double ?? 1
        guard let jpeg = try cdp("Page.captureScreenshot", ["format": "jpeg", "quality": 70]).str("data") else { return nil }
        guard dpr.isFinite, dpr > 1.05,
              let data = Data(base64Encoded: jpeg),
              let image = NSBitmapImageRep(data: data)?.cgImage else { return jpeg }
        let size = CGSize(width: max(1, (Double(image.width) / dpr).rounded()),
                          height: max(1, (Double(image.height) / dpr).rounded()))
        return try jpegBase64(image, size: size)
    }
    override func responseBody(_ requestID: String) throws -> String {
        let r = try cdp("Network.getResponseBody", ["requestId": requestID]), body = r.str("body") ?? ""
        if r.bool("base64Encoded") == true { return "Binary body, \(body.count * 3 / 4) bytes." }
        return body.count > 20_000 ? String(body.prefix(20_000)) + "\n… (first 20000 of \(body.count) characters)" : body
    }
    override func network(filter: String?, limit: Int) throws -> String {
        let rows = try records().requests.filter { filter == nil || ($0.str("url") ?? "").localizedCaseInsensitiveContains(filter!) }
        return listing("Requests since mac-cu connected to this tab (request id first; use it with response_body):", rows.suffix(limit).map { r in
            "\(r["id"] ?? "") \(r["method"] ?? "") \(r["status"] ?? r["failed"].map { "failed: \($0)" } ?? "pending") \(r["type"] ?? "") \(r["url"] ?? "")\(r["mime"].map { " (\($0))" } ?? "")"
        })
    }
    override func console(limit: Int) throws -> String { listing("Console messages since mac-cu connected to this tab:", Array(try records().console.suffix(limit))) }
    override func cookies() throws -> String {
        listing("Cookies of this tab:", (try cdp("Network.getCookies", [:]).dicts("cookies") ?? []).map { c in
            let v = "\(c["value"] ?? "")"
            let fl = [c.bool("httpOnly") == true ? "HttpOnly" : nil, c.bool("secure") == true ? "Secure" : nil].compactMap { $0 }.joined(separator: " ")
            return "\(c["name"] ?? "")=\(v.count > 60 ? v.prefix(60) + "…" : v) domain=\(c["domain"] ?? "") \(fl)"
        })
    }
    override func click(_ index: Int) throws -> String {
        func hitTest(afterMove: Bool = false) throws -> [String: Any] {
            let result = try evaluate(elementScript(index, """
                function center() {
                  if (!el.isConnected || el.ownerDocument !== document) return 'Element \(index) is detached.';
                  const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
                  if (!r.width || !r.height || !el.checkVisibility({checkOpacity:true, checkVisibilityCSS:true}))
                    return 'Element \(index) is hidden or has no size.';
                  const hit = document.elementFromPoint(x, y);
                  if (!hit) return 'No hit at the center of element \(index).';
                  if (hit !== el && !el.contains(hit))
                    return 'Element \(index) is covered by ' + hit.tagName.toLowerCase() + (hit.id ? '#' + hit.id : '') +
                      ' "' + (hit.getAttribute('aria-label') || hit.textContent || '').trim().slice(0, 40) + '".';
                  return {x, y, documentID:state?.id};
                }
                const point = center();
                if (typeof point === 'string' || document.visibilityState !== 'hidden') return point;
                if (\(afterMove)) return 'The tab was hidden after hover.';
                el.focus();
                const focused = center();
                if (typeof focused === 'string') return focused;
                el.click(); return {scriptClick:true};
                """, scroll: !afterMove))
            guard let point = result as? [String: Any] else { throw ToolError(result as? String ?? "Could not hit-test element \(index).") }
            return point
        }
        let point = try hitTest()
        if point.bool("scriptClick") == true { return "clicked by script: the tab is not shown, so it takes no mouse events" }
        guard let x = point.dbl("x"), let y = point.dbl("y"), x.isFinite, y.isFinite, let document = point.str("documentID")
        else { throw ToolError("Could not identify the click target. Read the page again.") }
        _ = try cdp("Input.dispatchMouseEvent", ["type": "mouseMoved", "x": x, "y": y])
        let afterHover = try hitTest(afterMove: true)
        guard afterHover.dbl("x") == x, afterHover.dbl("y") == y, afterHover.str("documentID") == document else {
            throw ToolError("Could not confirm the click target after hover.")
        }
        for t in ["mousePressed", "mouseReleased"] { _ = try cdp("Input.dispatchMouseEvent", ["type": t, "x": x, "y": y, "button": "left", "clickCount": 1]) }
        return String(format: "clicked at (%.0f, %.0f)", x.rounded(.towardZero), y.rounded(.towardZero))
    }
    override func fill(_ index: Int, _ text: String) throws -> String {
        let s = try evaluate(elementScript(index, "if (el.tagName === 'SELECT' || \(text.isEmpty)) return 'script'; el.focus(); if (el.isContentEditable) getSelection().selectAllChildren(el); else if (el.select) el.select(); return 'focused';"))
        if s as? String == "focused" { _ = try cdp("Input.insertText", ["text": text]); return "filled" }
        return s as? String == "script" ? json(try evaluate(fillScript(index, text))) : json(s)
    }
    override func press(_ combination: String) throws -> String {
        var parts = combination.components(separatedBy: "+")
        if combination.hasSuffix("+") { parts = parts.dropLast(2) + ["+"] }
        let name = parts.removeLast(), lower = name.lowercased().replacingOccurrences(of: "arrow", with: "")
        let modBits = ["alt": 1, "option": 1, "ctrl": 2, "control": 2, "cmd": 4, "command": 4, "meta": 4, "shift": 8]
        var mods = 0
        for m in parts where !m.isEmpty {
            guard let b = modBits[m.lowercased()] else { throw ToolError("Unknown modifier \"\(m)\" in \"\(combination)\". Use cmd, ctrl, alt or shift.") }
            mods |= b
        }
        var ev: [String: Any] = ["modifiers": mods]
        if let (code, kc) = cdpKeys[lower] {
            ev.merge(["key": code == "Space" ? " " : code, "code": code, "windowsVirtualKeyCode": kc]) { $1 }
            if let t = code == "Enter" ? "\r" : code == "Space" ? " " : nil { ev["text"] = t }
        } else if name.count == 1 {
            let key = mods & 8 != 0 ? name.uppercased() : name, up = name.uppercased()
            ev.merge(["key": key, "windowsVirtualKeyCode": Int(up.unicodeScalars.first!.value)]) { $1 }
            if let ch = up.first, ch.isLetter, ch.isASCII { ev["code"] = "Key\(up)" }
            if let ch = name.first, ch.isNumber, ch.isASCII { ev["code"] = "Digit\(name)" }
            if mods & 6 == 0 { ev["text"] = key }
        } else {
            throw ToolError("Unknown key \"\(name)\". Use Enter, Tab, Escape, Backspace, Delete, Space, ArrowUp/Down/Left/Right, PageUp, PageDown, Home, End, or one character.")
        }
        if mods & 4 != 0, let cmd = ["a": "selectAll", "c": "copy", "x": "cut", "v": "paste", "z": "undo"][lower] { ev["commands"] = [cmd] }
        for t in [ev["text"] == nil ? "rawKeyDown" : "keyDown", "keyUp"] { ev["type"] = t; _ = try cdp("Input.dispatchKeyEvent", ev); ev["text"] = nil }
        return "pressed \(combination)"
    }
}

// MARK: - Page JS helpers

private let consoleHook = """
    if (!window.__mcuLog) { window.__mcuLog = []; for (const k of ['log','info','warn','error']) { const o = console[k];
      console[k] = function (...a) { try { window.__mcuLog.push(k + ': ' + a.map(x => typeof x === 'string' ? x : JSON.stringify(x)).join(' '));
        if (window.__mcuLog.length > 300) window.__mcuLog.shift(); } catch (e) {} return o.apply(this, a); }; }
      addEventListener('error', e => window.__mcuLog.push('exception: ' + e.message)); }
    """
private func pageScript(textLimit: Int, mark: Bool = true) -> String {
    """
    (() => { const mark = \(mark), out = [], clean = s => String(s || '').replace(/\\s+/g, ' ').trim().slice(0, 80);
      const sel = 'a[href],button,input,select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=tab],[role=menuitem],[role=option],[role=switch],[role=textbox],[contenteditable=""],[contenteditable=true],[onclick]';
      let state = window.__mcuPage;
      if (mark && !state) {
        document.querySelectorAll('[data-mcu]').forEach(e => e.removeAttribute('data-mcu'));
        state = window.__mcuPage = {id: crypto.getRandomValues(new Uint32Array(4)).join('.'), ids: new WeakMap(), marked: new Map()};
        window.__mcuNextId = 0;
      }
      let next = window.__mcuNextId ?? 0;
      const marked = new Map(), onScreen = [], offScreen = [];
      let total = 0;
      for (const el of document.querySelectorAll(sel)) {
        const r = el.getBoundingClientRect(), st = getComputedStyle(el);
        if (!r.width || !r.height || st.visibility === 'hidden' || st.display === 'none') continue;
        const visible = r.bottom > 0 && r.top < innerHeight && r.right > 0 && r.left < innerWidth;
        const group = visible ? onScreen : offScreen;
        if (group.length < 500) group.push({el, visible, order: total});
        total++;
      }
      const selected = onScreen.concat(offScreen.slice(0, 500 - onScreen.length));
      for (const {el, visible} of selected.sort((a, b) => a.order - b.order)) {
        const n = state?.ids.get(el) ?? next++;
        if (mark) {
          state.ids.set(el, n); marked.set(n, el);
          if (el.getAttribute('data-mcu') !== String(n)) el.setAttribute('data-mcu', n);
        }
        const field = el.matches('textarea,select') || (el.tagName === 'INPUT' && !/^(submit|button|reset|image|checkbox|radio)$/.test(el.type));
        const label = clean(el.getAttribute('aria-label') || (field ? '' : el.innerText || el.value) || el.title || el.alt);
        const value = el.tagName === 'SELECT' ? el.selectedOptions[0]?.text : el.value;
        let line = n + ' ' + el.tagName.toLowerCase() + (el.type && el.tagName !== 'BUTTON' ? '[' + el.type + ']' : '');
        if (el.getAttribute('role')) line += ' role=' + el.getAttribute('role'); if (label) line += ' "' + label + '"';
        if (field && value) line += el.type === 'password' ? ' value=(hidden)' : ' value="' + clean(value) + '"';
        if (el.placeholder) line += ' placeholder="' + clean(el.placeholder) + '"'; if (el.href) line += ' href=' + String(el.href).slice(0, 120);
        if (el.checked) line += ' checked'; if (el.disabled) line += ' disabled'; if (!visible) line += ' offscreen';
        out.push(line); }
      if (mark) {
        for (const [id, el] of state.marked) if (!marked.has(id)) el.removeAttribute('data-mcu');
        state.marked = marked;
        window.__mcuNextId = next;
      }
      const text = (document.body ? document.body.innerText : '').replace(/\\n{3,}/g, '\\n\\n');
      let hash = 0x811c9dc5, secondHash = 5381;
      if (mark) for (let i = 0; i < text.length; i++) {
        const c = text.charCodeAt(i); hash = Math.imul(hash ^ c, 0x01000193); secondHash = Math.imul(secondHash, 33) ^ c;
      }
      return {documentID: state?.id, title: document.title, url: location.href, ready: document.readyState,
              elements: out, total, truncated: total > out.length, text: text.slice(0, \(textLimit)), textLength: text.length, textHash: hash + ':' + secondHash};
    })()
    """
}
func jsString(_ text: String) -> String { String(String(decoding: encodeJSON([text])!, as: UTF8.self).dropFirst().dropLast()) }
private func elementScript(_ index: Int, _ body: String, scroll: Bool = true) -> String {
    "(() => { const state = window.__mcuPage, el = state ? state.marked.get(\(index)) : document.querySelector('[data-mcu=\"\(index)\"]'); if (!el?.isConnected || el.ownerDocument !== document) return 'No element \(index). Read the page again with the page action.'; \(scroll ? "el.scrollIntoView({block: 'center', behavior: 'instant'});" : "") \(body) })()"
}
private func fillScript(_ index: Int, _ text: String) -> String {
    elementScript(index, "el.focus(); const v = \(jsString(text)); if (el.isContentEditable) el.textContent = v; else { const d = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value'); if (d && d.set) d.set.call(el, v); else el.value = v; } el.dispatchEvent(new Event('input', {bubbles: true})); el.dispatchEvent(new Event('change', {bubbles: true})); return 'filled';")
}
func json(_ value: Any?) -> String {
    guard let value, !(value is NSNull) else { return "null" }
    if let text = value as? String { return text }
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .prettyPrinted, .withoutEscapingSlashes]) else { return "\(value)" }
    return String(decoding: data, as: UTF8.self)
}
private func waitForPage(_ engine: BrowserEngine, selector: String?, seconds: Double) throws -> String {
    let check = "document.readyState === 'complete'" + (selector.map { " && !!document.querySelector(\(jsString($0)))" } ?? "")
    let end = Date().addingTimeInterval(min(max(seconds, 0.5), 30)); usleep(300_000)
    while Date() < end {
        do { if try engine.evaluate(check) as? Bool == true { return "ready" } }
        catch let e as ToolError where e.message == missingTab { throw e }
        catch let e as ToolError where e.message.contains("does not allow JavaScript") {
            return "done; mac-cu cannot check the page because \(engine.appName) does not allow JavaScript from Apple Events"
        } catch {}
        usleep(250_000)
    }
    throw ToolError("The page was not ready after \(Int(seconds)) seconds" + (selector.map { " (selector \($0))" } ?? "") + ".")
}

// MARK: - apple_events engine

private final class AppleEventsBrowser: BrowserEngine {
    let bundleID: String, safari: Bool
    override var pid: pid_t? { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier }
    private var curTab: String { safari ? "current tab of front window" : "active tab of front window" }
    init(name: String) throws {
        let b = try session(for: name)
        guard let bid = b.app.bundleIdentifier else { throw ToolError("\(name) has no bundle ID.") }
        if bid.hasPrefix("org.mozilla.") { throw ToolError("Firefox cannot run JavaScript through Apple Events. Use \"engine\": \"devtools\", or get_app_state and act.") }
        (bundleID, safari) = (bid, bid.hasPrefix("com.apple.Safari")); super.init(appName: b.name)
    }
    private func script(_ body: String) throws -> String {
        let src = "tell application id \"\(bundleID)\"\n\(body)\nend tell"
        let (out, fail): (String, (String, Int)?) = DispatchQueue.main.sync {
            var err: NSDictionary?
            let res = NSAppleScript(source: src)?.executeAndReturnError(&err)
            return err.map { ("", ($0[NSAppleScript.errorMessage] as? String ?? "\($0)", $0[NSAppleScript.errorNumber] as? Int ?? 0)) } ?? (res?.stringValue ?? "", nil)
        }
        guard let (msg, num) = fail else { return out }
        if num == -1743 { throw ToolError("macOS did not allow Apple Events to \(appName). In System Settings > Privacy & Security > Automation, the user turns on \(appName) under mac-cu.") }
        if msg.contains("JavaScript") || num == 12 {
            let menu = safari ? "Safari > Settings > Advanced > Show features for web developers, then Develop > Allow JavaScript from Apple Events"
                              : "View > Developer > Allow JavaScript from Apple Events"
            throw ToolError("\(appName) does not allow JavaScript from Apple Events. The user turns it on: \(menu). Ask the user first; it is a browser setting. Or use \"engine\": \"devtools\". (\(msg))")
        }
        throw ToolError("\(appName): \(msg) (\(num))")
    }
    private func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
    private func wt(_ tab: String) throws -> (Int, Int) {
        let p = tab.split(separator: ".").compactMap { Int($0) }
        guard p.count == 2 else { throw ToolError("tab is \"window.tab\" from the tabs action, for example \"1.2\".") }
        return (p[0], p[1])
    }
    override func tabs() throws -> String {
        let raw = try script("""
            set out to ""
            -- Inside a browser's tell block, the word tab names its tab class, not the character.
            set sep to character id 9
            repeat with w from 1 to count of windows
              try
                set a to \(safari ? "index of current tab of window w" : "active tab index of window w")
                repeat with t from 1 to count of tabs of window w
                  set out to out & (w as text) & "." & (t as text) & sep & ((t = a) as text) & sep & (\(safari ? "name" : "title") of tab t of window w) & sep & (URL of tab t of window w) & linefeed
                end repeat
              end try
            end repeat
            out
            """)
        let lines = raw.split(separator: "\n").map { l -> String in
            let f = l.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return f.count >= 4 ? "\(f[0])\(f[1] == "true" ? " *" : "") \(f[2]) — \(f[3])" : String(l)
        }
        return lines.isEmpty ? "No open tabs." : "Tabs (window.tab, * = shown in its window; window 1 is the front window):\n" + lines.joined(separator: "\n")
    }
    override func nav(_ action: String, _ arg: String) throws {
        switch action {
        case "open":
            _ = try script(safari
                ? "if (count of documents) = 0 then make new document\ntell front window to set current tab to (make new tab with properties {URL:\(q(arg))})"
                : "if (count of windows) = 0 then make new window\ntell front window to make new tab with properties {URL:\(q(arg))}")
        case "navigate": _ = try script("set URL of \(curTab) to \(q(arg))")
        case "select_tab":
            let (w, t) = try wt(arg)
            _ = try script((safari ? "set current tab of window \(w) to tab \(t) of window \(w)" : "set active tab index of window \(w) to \(t)") + "\nset index of window \(w) to 1")
        case "close_tab": let (w, t) = try wt(arg); _ = try script("close tab \(t) of window \(w)")
        default:
            if safari { _ = try evaluate(action == "reload" ? "location.reload()" : "history.\(action)()") }
            else { _ = try script("tell \(curTab) to \(action == "back" ? "go back" : action == "forward" ? "go forward" : "reload")") }
        }
    }
    override func evaluate(_ expr: String) throws -> Any? {
        let w = "(() => { \(consoleHook)\n try { const v = eval(\(jsString(expr))); return JSON.stringify({v: v === undefined ? null : v}); } catch (e) { return JSON.stringify({error: String(e)}); } })()"
        let raw = try script(safari ? "do JavaScript \(q(w)) in \(curTab)" : "execute \(curTab) javascript \(q(w))")
        guard let res = parseJSONDict(Data(raw.utf8)) else { throw ToolError("No result from the page (\(raw.isEmpty ? "empty" : raw)). Pages such as chrome:// do not run JavaScript.") }
        if let err = res.str("error") { throw ToolError("JavaScript error: \(err)") }
        return res["v"]
    }
    override func screenshot() throws -> String? { let b = try session(for: appName); return frontWindow(of: b).flatMap { capture(session: b, window: $0) } }
    override func network(filter: String?, limit: Int) throws -> String {
        let rows = try evaluate("performance.getEntries().filter(e => e.entryType === 'navigation' || e.entryType === 'resource').map(e => [e.entryType === 'navigation' ? 'document' : e.initiatorType, e.responseStatus || '', Math.round(e.duration), e.transferSize, e.name])") as? [[Any]] ?? []
        let lines = rows.map { $0.map { "\($0)" } }.filter { filter == nil || $0.last!.localizedCaseInsensitiveContains(filter!) }.suffix(limit)
            .map { "\($0[0]) status=\($0[1].isEmpty ? "?" : $0[1]) \($0[2])ms \($0[3])B \($0[4])" }
        return listing("Requests of this page from the browser's performance records (no headers or bodies; use engine devtools for those):", lines)
    }
    override func console(limit: Int) throws -> String {
        listing("Console messages since mac-cu first ran JavaScript in this page:", Array((try evaluate("window.__mcuLog || []") as? [String] ?? []).suffix(limit)))
    }
    override func cookies() throws -> String {
        listing("Cookies that the page can read (not HttpOnly; use engine devtools for all):",
                (try evaluate("document.cookie") as? String ?? "").split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) })
    }
}

// MARK: - devtools engine (separate Chrome via CDP)

func ownedDebuggerURL(_ address: String, port: Int) throws -> URL {
    guard (1...65535).contains(port), let parts = URLComponents(string: address),
          parts.scheme == "ws", ["127.0.0.1", "localhost", "[::1]"].contains(parts.percentEncodedHost?.lowercased()),
          parts.port == port, parts.user == nil, parts.password == nil, parts.fragment == nil, let url = parts.url
    else { throw ToolError("Refused a debugger WebSocket outside the owned loopback endpoint.") }
    return url
}

private let missingTab = "The selected Chrome tab is unavailable. Use tabs, open, or select_tab."
func selectedDevToolsPage(_ targetID: String?, in pages: [[String: Any]]) throws -> [String: Any] {
    guard let targetID, let page = pages.first(where: { $0.str("targetId") == targetID }) else { throw ToolError(missingTab) }
    return page
}

private final class LocalDebuggerSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

private final class DevTools: CDPEngine {
    static var shared: DevTools?
    private let process = Process(), profile = supportFolder.appendingPathComponent("browser-profile")
    private var started: [UInt64]?, endpoint: URL?, targetID: String?, sessionID: String?, socket: URLSessionWebSocketTask?
    private let transport: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: LocalDebuggerSession(), delegateQueue: nil)
    }()
    private let lock = NSLock()
    private var nextID = 0, waiters: [Int: DispatchSemaphore] = [:], replies: [Int: [String: Any]] = [:]
    private var requestOrder: [String] = [], requests: [String: [String: Any]] = [:], consoleLines: [String] = []
    init() { super.init(appName: "Google Chrome") }
    deinit { transport.invalidateAndCancel() }

    private func startIdentity() -> [UInt64]? {
        guard process.isRunning else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process.processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else { return nil }
        return [info.pbi_start_tvsec, info.pbi_start_tvusec]
    }
    override var pid: pid_t? {
        guard let started, startIdentity() == started else { return nil }
        return process.processIdentifier
    }
    static func connect(action: String) throws -> DevTools {
        try approve("Google Chrome (devtools)", bundleID: "mac-cu.devtools")
        let management = ["tabs", "open", "select_tab", "close_tab", "quit"].contains(action)
        let dt: DevTools
        if let existing = shared, existing.process.isRunning {
            dt = existing
        } else {
            if action == "quit" { throw ToolError("There is no running devtools Chrome owned by mac-cu.") }
            if shared != nil && !management { throw ToolError(missingTab) }
            dt = DevTools()
            try dt.launch(selectInitialTab: shared == nil)
            shared = dt
        }
        if !management {
            _ = try selectedDevToolsPage(dt.targetID, in: dt.pages())
            guard dt.lock.withLock({ dt.sessionID != nil }) else { throw ToolError(missingTab) }
        }
        return dt
    }
    private func launch(selectInitialTab: Bool) throws {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
              let exe = Bundle(url: app)?.executableURL else { throw ToolError("Google Chrome is not installed.") }
        let front = frontmostPID()
        process.executableURL = exe
        process.arguments = ["--remote-debugging-port=0", "--remote-debugging-address=127.0.0.1",
                             "--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check", "about:blank"]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        started = startIdentity()
        do {
            let file = profile.appendingPathComponent("DevToolsActivePort")
            for _ in 0..<60 {
                guard let pid else { throw ToolError("The launched Chrome exited or changed identity. Its devtools profile may already be in use.") }
                let lines = (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n") ?? []
                if lines.count == 2, let port = Int(lines[0]), (1...65535).contains(port),
                   lines[1].hasPrefix("/devtools/browser/"), UUID(uuidString: String(lines[1].dropFirst("/devtools/browser/".count))) != nil {
                    // A previous Chrome can leave DevToolsActivePort behind. Verify the listener against this child.
                    let listener = shell("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-iTCP@127.0.0.1:\(port)", "-sTCP:LISTEN", "-Fn"], timeout: 2)
                    if listener.status == 0, listener.output.split(separator: "\n").contains("n127.0.0.1:\(port)"), self.pid == pid {
                        let url = try ownedDebuggerURL("ws://127.0.0.1:\(port)\(lines[1])", port: port)
                        endpoint = url
                        let task = transport.webSocketTask(with: url); task.maximumMessageSize = 64 * 1024 * 1024
                        socket = task; task.resume(); receive(task)
                        if selectInitialTab, let page = try pages().first, let id = page.str("targetId") { try attach(id) }
                        if let front, front != pid, frontmostPID() == pid { NSRunningApplication(processIdentifier: front)?.activate() }
                        return
                    }
                }
                usleep(250_000)
            }
            throw ToolError("The launched Chrome did not publish an owned devtools listener in \(profile.path).")
        } catch {
            if pid != nil { process.terminate() }
            if process.isRunning { DevTools.shared = self }
            throw error
        }
    }
    private func pages() throws -> [[String: Any]] {
        (try send("Target.getTargets").dicts("targetInfos") ?? []).filter { $0.str("type") == "page" }
    }
    private func attach(_ id: String) throws {
        if let previous = lock.withLock({ sessionID }) { _ = try? send("Target.detachFromTarget", ["sessionId": previous]) }
        targetID = id
        lock.withLock { sessionID = nil; requestOrder.removeAll(); requests.removeAll(); consoleLines.removeAll() }
        guard let session = try send("Target.attachToTarget", ["targetId": id, "flatten": true]).str("sessionId") else { throw ToolError(missingTab) }
        lock.withLock { sessionID = session }
        _ = try cdp("Network.enable", [:]); _ = try cdp("Runtime.enable", [:])
    }
    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] res in
            guard let self else { return }
            guard case .success(let msg) = res else {
                self.lock.withLock { self.sessionID = nil; self.waiters.values.forEach { $0.signal() } }
                return
            }
            if case .string(let text) = msg, let obj = parseJSONDict(Data(text.utf8)) { self.handle(obj) }
            self.receive(task)
        }
    }
    private func send(_ method: String, _ params: [String: Any] = [:], session: String? = nil, timeout: Double = 20) throws -> [String: Any] {
        guard pid != nil, let endpoint, let socket, socket.originalRequest?.url == endpoint else { throw ToolError("Not connected to the devtools Chrome.") }
        let waiter = DispatchSemaphore(value: 0), id = lock.withLock { nextID += 1; waiters[nextID] = waiter; return nextID }
        var command: [String: Any] = ["id": id, "method": method, "params": params]
        command["sessionId"] = session
        let data = try JSONSerialization.data(withJSONObject: command)
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
        let ok = waiter.wait(timeout: .now() + timeout) == .success
        let reply = lock.withLock { waiters[id] = nil; return replies.removeValue(forKey: id) }
        guard ok, let reply else { throw ToolError("\(method): no answer from the devtools Chrome.") }
        if let err = reply.dict("error") { throw ToolError("\(method): \(err["message"] ?? err)") }
        return reply.dict("result") ?? [:]
    }
    private func handle(_ msg: [String: Any]) {
        lock.withLock {
            if let id = msg.int("id") { if let waiter = waiters[id] { replies[id] = msg; waiter.signal() }; return }
            let p = msg.dict("params") ?? [:]
            if msg.str("method") == "Target.detachedFromTarget", p.str("sessionId") == sessionID { sessionID = nil; return }
            guard let sessionID, msg.str("sessionId") == sessionID else { return }
            switch msg.str("method") {
            case "Network.requestWillBeSent":
                guard let id = p.str("requestId"), let req = p.dict("request") else { return }
                if requests[id] == nil { requestOrder.append(id) }
                requests[id] = ["id": id, "method": req["method"] ?? "", "url": req["url"] ?? "", "type": p["type"] ?? ""]
                if requestOrder.count > 500 { requests[requestOrder.removeFirst()] = nil }
            case "Network.responseReceived":
                guard let id = p.str("requestId"), let res = p.dict("response") else { return }
                requests[id]?["status"] = res["status"]; requests[id]?["mime"] = res["mimeType"]
            case "Network.loadingFailed": if let id = p.str("requestId") { requests[id]?["failed"] = p["errorText"] }
            case "Runtime.consoleAPICalled":
                consoleLines.append("\(p["type"] ?? "log"): " + (p.dicts("args") ?? []).map { "\($0["value"] ?? $0["description"] ?? $0["type"] ?? "")" }.joined(separator: " "))
            case "Runtime.exceptionThrown":
                let d = p.dict("exceptionDetails") ?? [:]; consoleLines.append("exception: \(d.dict("exception")?["description"] ?? d["text"] ?? "")")
            default: return
            }
            if consoleLines.count > 300 { consoleLines.removeFirst(consoleLines.count - 300) }
        }
    }
    override func cdp(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        guard let session = lock.withLock({ sessionID }) else { throw ToolError(missingTab) }
        do { return try send(method, params, session: session) }
        catch let error as ToolError {
            if lock.withLock({ sessionID != session }) || error.message.contains("Session with given id not found") { throw ToolError(missingTab) }
            throw error
        }
    }
    override func records() throws -> (requests: [[String: Any]], console: [String]) {
        try lock.withLock {
            guard sessionID != nil else { throw ToolError(missingTab) }
            return (requestOrder.compactMap { requests[$0] }, consoleLines)
        }
    }
    override func tabs() throws -> String {
        let rows = try pages().map { page -> [String: Any] in var row = page; row["id"] = page["targetId"]; return row }
        return tabList(rows, current: { $0.str("id") == targetID }, empty: nil)
    }
    override func nav(_ action: String, _ arg: String) throws {
        switch action {
        case "open":
            guard let id = try send("Target.createTarget", ["url": arg]).str("targetId") else { throw ToolError("The devtools Chrome did not open a tab.") }
            try attach(id)
        case "navigate": if let err = try cdp("Page.navigate", ["url": arg]).str("errorText") { throw ToolError("Could not open \(arg): \(err)") }
        case "select_tab", "close_tab":
            _ = try selectedDevToolsPage(arg, in: pages())
            if action == "select_tab" { _ = try send("Target.activateTarget", ["targetId": arg]); try attach(arg) }
            else {
                _ = try send("Target.closeTarget", ["targetId": arg])
                if arg == targetID { targetID = nil; lock.withLock { sessionID = nil } }
            }
        default: _ = action == "reload" ? try cdp("Page.reload", [:]) : try evaluate("history.\(action)()")
        }
    }
    override func quit() throws {
        guard pid != nil else { throw ToolError("Could not verify the owned devtools Chrome PID.") }
        _ = try? send("Browser.close", timeout: 2)
        for _ in 0..<20 where process.isRunning { usleep(50_000) }
        if process.isRunning {
            guard pid != nil else { throw ToolError("The devtools Chrome PID changed before termination.") }
            process.terminate()
            for _ in 0..<40 where process.isRunning { usleep(50_000) }
        }
        guard !process.isRunning else { throw ToolError("The owned devtools Chrome is still running after the quit request.") }
        socket?.cancel(with: .goingAway, reason: nil); DevTools.shared = nil
    }
}

// MARK: - Chrome extension native messaging host & engine

func validateChromeSocketPath(_ url: URL) throws {
    guard url.path.utf8.count < 100 else { throw ToolError("Chrome extension socket path must be under 100 bytes: \(url.path)") }
}

// Exclude stale-socket pruning during the short interval between bind and listen.
private func withChromeSocketDirectory<T>(_ operation: () throws -> T) throws -> T {
    let directory = open(extensionSockets.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(directory) }
    guard flock(directory, LOCK_EX) == 0 else { throw ToolError("Could not lock the Chrome extension socket directory.") }
    return try operation()
}

func runNativeHost() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let endpoint = extensionSockets.appendingPathComponent("\(UUID().uuidString.prefix(18)).sock")
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    guard server >= 0 else { exit(1) }
    do {
        try validateChromeSocketPath(endpoint)
        try FileManager.default.createDirectory(at: extensionSockets, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try withChromeSocketDirectory {
            guard withAddress(endpoint, { bind(server, $0, $1) }) == 0 else { throw ToolError("Could not bind extension socket.") }
            guard chmod(endpoint.path, 0o600) == 0, listen(server, 16) == 0 else {
                unlink(endpoint.path); throw ToolError("Could not listen on extension socket.")
            }
        }
    } catch { exit(1) }
    let host = executablePath(of: getpid()), lock = NSLock(); var waiting: [String: Int32] = [:]
    Thread.detachNewThread {
        while true {
            guard let client = acceptClient(server) else { continue }
            Thread.detachNewThread {
                defer { close(client) }
                if let peer = refusal(of: client, host: host) {
                    readLines(client) { line in
                        let err = "The mac-cu extension host refused \(peer): only mac-cu at \(host ?? "its own path") may use the extension. After a plugin update, run setup.py again and reload mac-cu in chrome://extensions (Chrome then starts the host from the new folder)."
                        _ = writeJSONLine(client, ["id": parseJSONDict(line)?.str("id") ?? "", "error": err]); return false
                    }; return
                }
                readLines(client) { line in
                    guard let id = parseJSONDict(line)?.str("id") else { return true }
                    var len = UInt32(line.count).littleEndian
                    lock.withLock { waiting[id] = client; FileHandle.standardOutput.write(Data(bytes: &len, count: 4) + line) }
                    return true
                }
                lock.withLock { waiting = waiting.filter { $0.value != client } }
            }
        }
    }
    let input = FileHandle.standardInput
    while autoreleasepool(invoking: {
        let hdr = input.readData(ofLength: 4); guard hdr.count == 4 else { return false }
        let msg = input.readData(ofLength: Int(hdr.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian))
        if let id = parseJSONDict(msg)?.str("id"), let c = lock.withLock({ waiting.removeValue(forKey: id) }) { _ = writeAll(c, msg + Data([0x0a])) }
        return true
    }) {}
    unlink(endpoint.path); exit(0)
}

private final class ChromeExtension: CDPEngine {
    private let chromePID: pid_t
    override var pid: pid_t? { chromePID }
    private let endpoint: URL
    init(profile: String?) throws {
        let chrome = try session(for: "com.google.Chrome")
        chromePID = chrome.app.processIdentifier
        endpoint = try Self.select(profile: profile)
        super.init(appName: chrome.name)
    }
    private static func liveSockets() throws -> [URL] {
        try withChromeSocketDirectory {
            let paths = try FileManager.default.contentsOfDirectory(at: extensionSockets, includingPropertiesForKeys: nil)
            return try paths.filter { path in
                guard path.pathExtension == "sock" else { return false }
                var info = stat()
                guard lstat(path.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return false }
                try validateChromeSocketPath(path)
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { throw ToolError("Could not probe Chrome extension sockets.") }
                defer { close(fd) }
                let failure = withAddress(path) { Darwin.connect(fd, $0, $1) == 0 ? 0 : errno }
                switch failure {
                case 0: return true
                case ENOENT: return false
                case ECONNREFUSED: unlink(path.path); return false
                default: throw ToolError("Could not probe Chrome extension socket \(path.lastPathComponent) (errno \(failure)).")
                }
            }
        }
    }
    private static func select(profile: String?) throws -> URL {
        try validateChromeSocketPath(extensionSockets.appendingPathComponent("00000000-0000-0000.sock"))
        for _ in 0..<20 {
            let live: [URL]
            do { live = try liveSockets() }
            catch let error as POSIXError where error.code == .ENOENT { usleep(250_000); continue }
            if live.count == 1, profile == nil { return live[0] }
            if !live.isEmpty {
                var profiles: [(String, URL)] = []
                for path in live {
                    guard let id = try exchange(path, "profile", [:], timeout: 5) as? String else { throw ToolError("The Chrome extension did not identify its profile.") }
                    profiles.append((id, path))
                }
                let matches = profiles.filter { $0.0 == profile }
                if matches.count == 1 { return matches[0].1 }
                throw ToolError("Specify a connected Chrome extension profile with profile. Live profile IDs: " + profiles.map(\.0).sorted().joined(separator: ", "))
            }
            usleep(250_000)
        }
        throw ToolError("The mac-cu Chrome extension does not answer. Is it installed? The user installs it once: chrome://extensions > Developer mode on > Load unpacked > the folder \(extensionFolder.path) (setup.py copies it there and registers its native messaging host; run setup.py first if the folder is missing). Ask the user before you change browser settings. If it is installed, it must be on, and Chrome must use the profile where it is installed. Or use \"engine\": \"apple_events\" or \"devtools\".")
    }
    private static func exchange(_ path: URL, _ method: String, _ params: [String: Any], timeout: Int) throws -> Any? {
        try validateChromeSocketPath(path)
        guard let fd = connectSocket(path) else { throw ToolError("The selected Chrome extension host disconnected. Check that its profile is open.") }
        defer { close(fd) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let id = UUID().uuidString
        guard writeJSONLine(fd, ["id": id, "method": method, "params": params]) else { throw ToolError("Could not send \(method) to the mac-cu Chrome extension.") }
        var reply: [String: Any]?
        readLines(fd) { data in guard let a = parseJSONDict(data), a.str("id") == id else { return true }; reply = a; return false }
        guard let reply else { throw ToolError("\(method): no answer from the mac-cu Chrome extension in \(timeout) seconds.") }
        if let err = reply.str("error") { throw ToolError("\(method): \(err)") }
        return reply["result"]
    }
    private func call(_ method: String, _ params: [String: Any] = [:], timeout: Int = 30) throws -> Any? {
        try Self.exchange(endpoint, method, params, timeout: timeout)
    }
    override func cdp(_ method: String, _ params: [String: Any]) throws -> [String: Any] { try call("cdp", ["method": method, "params": params]) as? [String: Any] ?? [:] }
    override func records() throws -> (requests: [[String: Any]], console: [String]) {
        let log = try call("log") as? [String: Any] ?? [:]; return (log.dicts("requests") ?? [], log["console"] as? [String] ?? [])
    }
    override func tabs() throws -> String { tabList(try call("tabs") as? [[String: Any]] ?? [], current: { $0.bool("current") == true }) }
    override func nav(_ action: String, _ arg: String) throws {
        let (m, key) = ["open": ("open", "url"), "navigate": ("navigate", "url"), "select_tab": ("select", "tab"), "close_tab": ("close", "tab")][action] ?? (action, nil)
        _ = try call(m, key.map { [$0: arg] } ?? [:])
    }
}

// MARK: - Tool, decide, and verify

func browserEngine(_ name: String?, browser: String?, profile: String? = nil, action: String = "page") throws -> BrowserEngine {
    switch name ?? "apple_events" {
    case "apple_events": return try AppleEventsBrowser(name: browser ?? "com.google.Chrome")
    case "devtools": return try DevTools.connect(action: action)
    case "extension": return try ChromeExtension(profile: profile)
    default: throw ToolError("engine is \"apple_events\", \"extension\" or \"devtools\".")
    }
}
private struct BrowserPage {
    let documentID: String?, url: String, header: String, elements: [String]
    let truncated: Bool
    let textHash: String?, textLength: Int, textSection: String, fullPage: String

    init(_ page: [String: Any]) {
        documentID = page.str("documentID")
        url = page.str("url") ?? ""
        header = "Tab: \(page["title"] ?? "") — \(url) (\(page["ready"] ?? ""))"
        elements = page["elements"] as? [String] ?? []
        textHash = page.str("textHash")
        textLength = page.int("textLength") ?? 0
        let shown = page.str("text") ?? ""
        textSection = "Text\(textLength > shown.count ? " (first \(shown.count) of \(textLength) characters; set text_limit for more)" : ""):\n\(shown)"
        truncated = page.bool("truncated") == true
        let cut = truncated ? "\nThe page elements were cut at 500." : ""
        fullPage = "\(header)\n\(elements.count) elements. Use these numbers with click and fill; read the page again after it changes.\n\(elements.joined(separator: "\n"))\(cut)\n\n\(textSection)"
    }

    func compact(since previous: BrowserPage) -> String {
        guard url == previous.url, truncated == previous.truncated else { return fullPage }
        let old = previous.elements.map { ($0.prefix { $0 != " " }, $0) }
        let new = elements.map { ($0.prefix { $0 != " " }, $0) }
        let oldByID = Dictionary(old, uniquingKeysWith: { first, _ in first })
        let newIDs = Set(new.map(\.0))
        guard old.map(\.0).filter(newIDs.contains) == new.map(\.0).filter({ oldByID[$0] != nil }) else { return fullPage }
        var changes = new.compactMap { id, line -> String? in
            guard let prior = oldByID[id] else { return "+ " + line }
            return line == prior ? nil : "~ " + line
        }
        changes += old.compactMap { id, line in newIDs.contains(id) ? nil : "- " + line }
        guard changes.count * 5 <= max(old.count, new.count) * 2 else { return fullPage }
        let sameText = textHash != nil && textHash == previous.textHash && textSection == previous.textSection
        let delta = ([header == previous.header ? "Page changes (tree:\"full\" for whole page):" : header] + changes
                     + [sameText ? "Text unchanged (\(textLength) chars)." : textSection]).joined(separator: "\n")
        return delta.utf8.count < fullPage.utf8.count ? delta : fullPage
    }
}

private struct BrowserPageKey: Hashable { let owner: UUID, engine: String, documentID: String }
// Only pages returned by the tool advance the delta baseline. Decide and verify use full reads.
private let browserPageLock = NSLock()
private var browserPages: [BrowserPageKey: BrowserPage] = [:]
private var browserPageOrder: [BrowserPageKey] = []

private func browserPageResponse(_ engine: BrowserEngine, args: [String: Any]) throws -> String {
    let page = BrowserPage(try engine.evaluate(pageScript(textLimit: args.int("text_limit") ?? 4000)) as? [String: Any] ?? [:])
    guard let owner = currentSession?.activityID, let documentID = page.documentID else { return page.fullPage }
    let key = BrowserPageKey(owner: owner, engine: args.str("engine") ?? "apple_events", documentID: documentID)
    return browserPageLock.withLock {
        let priorTab = browserPageOrder.last { $0.owner == key.owner && $0.engine == key.engine }
        let previous = browserPages.updateValue(page, forKey: key)
        browserPageOrder.removeAll { $0 == key }
        browserPageOrder.append(key)
        if browserPageOrder.count > 32 { browserPages.removeValue(forKey: browserPageOrder.removeFirst()) }
        guard args.str("tree") != "full", priorTab == key, let previous else { return page.fullPage }
        return page.compact(since: previous)
    }
}

func readPage(_ engine: BrowserEngine, textLimit: Int = 4000, mark: Bool = true) throws -> (text: String, elements: [String]) {
    let page = BrowserPage(try engine.evaluate(pageScript(textLimit: textLimit, mark: mark)) as? [String: Any] ?? [:])
    return (page.fullPage, page.elements)
}
func browserTool(_ args: [String: Any]) throws -> [String: Any] {
    guard let requestedAction = args.str("action") else { throw ToolError("browser needs \"action\".") }
    let action = requestedAction == "select" ? "select_tab" : requestedAction
    let engine = try browserEngine(args.str("engine"), browser: args.str("browser"), profile: args.str("profile"), action: action)
    let verify = Set(["open", "navigate", "select_tab", "back", "forward", "reload", "click", "fill", "key"]).contains(action) ? args.dict("verify") : nil
    let before = verify == nil ? nil : try? readPage(engine, mark: false).text
    func req(_ k: String) throws -> String {
        if let v = args.str(k), !v.isEmpty { return v }
        if let v = args[k] as? NSNumber { return v.stringValue }
        throw ToolError("\(action) needs \"\(k)\".")
    }
    func idx() throws -> Int { guard let v = args["element"] as? Int else { throw ToolError("\(action) needs \"element\" from the page action.") }; return v }
    let limit = args["limit"] as? Int ?? 50, wait15 = { try waitForPage(engine, selector: nil, seconds: 15) }
    var text: String, image: String?
    switch action {
    case "tabs": text = try engine.tabs()
    case "open": try engine.nav(action, try req("url")); text = "Opened a new tab: " + (try wait15())
    case "navigate": try engine.nav(action, try req("url")); text = "Navigated: " + (try wait15())
    case "select_tab": let t = try req("tab"); try engine.nav(action, t); text = "Selected tab \(t)."
    case "close_tab": let t = try req("tab"); try engine.nav(action, t); text = "Closed tab \(t)."
    case "back", "forward", "reload": try engine.nav(action, ""); text = "\(action): " + (try wait15())
    case "js": text = json(try engine.evaluate(try req("code")))
    case "page": text = try browserPageResponse(engine, args: args)
    case "click": text = try engine.click(try idx())
    case "fill": text = try engine.fill(try idx(), args.str("text") ?? "")
    case "key": text = try engine.press(try req("key"))
    case "wait": text = try waitForPage(engine, selector: args.str("selector"), seconds: args.dbl("seconds") ?? 10)
    case "screenshot":
        guard let jpeg = try engine.screenshot() else { throw ToolError(noScreenshot("No screenshot of the browser window.")) }
        (image, text) = (jpeg, "Screenshot of the \(engine is CDPEngine ? "page" : "browser window").")
    case "network": text = try engine.network(filter: args.str("filter"), limit: limit)
    case "response_body": text = try engine.responseBody(try req("request_id"))
    case "console": text = try engine.console(limit: limit)
    case "cookies": text = try engine.cookies()
    case "quit": try engine.quit(); text = "Closed the devtools Chrome."
    default: throw ToolError("Unknown browser action \"\(action)\".")
    }
    if let verify {
        if let owner = currentSession?.activityID {
            let eng = args.str("engine") ?? "apple_events"
            browserPageLock.withLock {
                browserPageOrder.removeAll { $0.owner == owner && $0.engine == eng }
                browserPages = browserPages.filter { !($0.key.owner == owner && $0.key.engine == eng) }
            }
        }
        text += "\n\n" + verifyPage(engine, verify, before: before)
    }
    if args.bool("read") == true, ["click", "fill", "key", "navigate", "select_tab"].contains(action) {
        do { text += "\n\n" + (try browserPageResponse(engine, args: args)) }
        catch { text += "\n\nPage read failed: " + ((error as? ToolError)?.message ?? error.localizedDescription) }
    }
    if action != "quit", let pid = engine.pid, let app = NSRunningApplication(processIdentifier: pid) {
        let s = sessions[pid] ?? Session(app: app); sessions[pid] = s
        if let w = frontWindow(of: s) { text = "Window: \"\(string(w, kAXTitleAttribute) ?? "")\", App: \(s.name).\n" + text }
    }
    guard let image else { return textResult(text) }
    return ["content": [["type": "text", "text": text], ["type": "image", "data": image, "mimeType": "image/jpeg"]]]
}

let pageIntro = "A web page: its visible interactive elements (number, tag[type], role=, \"label\", href=, flags), then its text."
private let decideRoles = [
    "a": "Link", "button": "Button", "textarea": "TextArea", "select": "PopUpButton", "summary": "DisclosureTriangle",
    "input[text]": "TextField", "input[search]": "SearchField", "input[email]": "TextField", "input[password]": "TextField",
    "input[number]": "TextField", "input[tel]": "TextField", "input[url]": "TextField", "input[checkbox]": "CheckBox",
    "input[radio]": "RadioButton", "input[submit]": "Button", "input[button]": "Button", "input[reset]": "Button",
]
func pageForDecide(_ page: String) -> String {
    guard let textStart = page.range(of: "\n\nText") else { return page }
    let lines = page[..<textStart.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2, Int(parts[0]) != nil,
              let role = decideRoles[parts[1]] ?? decideRoles[String(parts[1].prefix { $0 != "[" })] else { return String(line) }
        var rest = parts.count > 2 ? " " + parts[2] : ""
        if !rest.hasPrefix(" \""), !rest.hasPrefix(" role="), let r = rest.range(of: #" placeholder="[^"]*""#, options: .regularExpression) {
            let ph = rest[r].dropFirst(" placeholder=".count); rest.removeSubrange(r); rest = " " + ph + rest
        }
        return "\(parts[0]) \(role)\(rest)"
    }
    return lines.joined(separator: "\n") + page[textStart.lowerBound...]
}
func decidePage(_ engine: BrowserEngine, page: String, questions: Any?, source: String?, text: String?, model: String?) throws -> [DecideAnswer] {
    let input = try windowState(source: source ?? "tree", intro: pageIntro, slim: false, tree: { pageForDecide(page) }, picture: { try engine.screenshot() }, text: text)
    return try askDecide(questions: try decideQuestions(questions), state: input.state, zone: input.zone, lossy: input.lossy, model: model)
}
func verifyPage(_ engine: BrowserEngine, _ verify: [String: Any], before: String?) -> String {
    _ = try? waitForPage(engine, selector: nil, seconds: 10)
    guard var after = try? readPage(engine).text else { return "Verify failed: mac-cu could not read the page." }
    let end = Date().addingTimeInterval(2)
    while after == before, Date() < end { usleep(250_000); after = (try? readPage(engine).text) ?? after }
    if after == before { return "No change: the page is the same as before this action (checked without a decision model)." }
    do {
        let answers = try decidePage(engine, page: after, questions: verify["questions"], source: verify.str("source"), text: verify.str("text"), model: verify.str("model"))
        let lines = answers.map(\.line).joined(separator: "\n")
        return answers.allSatisfy(\.sure) ? "Verify:\n\(lines)\nThe page is not shown. Use the page action before you use element numbers." : "Verify:\n\(lines)\nNot sure: the page follows.\n\n" + after
    } catch {
        let reason = (error as? ToolError)?.message ?? (error as? DecisionServiceError)?.message ?? "The decision request could not be completed."
        return "Verify failed: \(reason)\n\n" + after
    }
}
