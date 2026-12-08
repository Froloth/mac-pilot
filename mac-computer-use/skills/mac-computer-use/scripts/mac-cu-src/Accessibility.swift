// Mac apps through Accessibility: numbered tree, actions, and background-capable input events.
import AppKit
import ApplicationServices

let maxElements = 1500, maxDepth = 60
let containerRoles: Set<String> = ["AXGroup", "AXUnknown", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem"]
let quietActions: Set<String> = ["AXShowMenu", "AXScrollToVisible"]

private func rawAXAttribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var r: CFTypeRef?; return AXUIElementCopyAttributeValue(el, name as CFString, &r) == .success ? r : nil
}
private func secureField(role: String?, subrole: String?) -> Bool { isSecureTextRole(role: role, subrole: subrole) }
private func secureField(_ element: AXUIElement, readAX: (AXUIElement, String) -> CFTypeRef? = rawAXAttribute) -> Bool {
    secureField(role: readAX(element, kAXRoleAttribute) as? String,
                subrole: readAX(element, kAXSubroleAttribute) as? String)
}
func axCredentialProbe(_ readAX: @escaping (AXUIElement, String) -> CFTypeRef? = rawAXAttribute) -> CredentialProbe<AXUIElement> {
    CredentialProbe(role: { readAX($0, kAXRoleAttribute) as? String }, subrole: { readAX($0, kAXSubroleAttribute) as? String },
                    identifier: { readAX($0, kAXIdentifierAttribute) as? String },
                    children: { readAX($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] }, parent: { element(readAX($0, kAXParentAttribute)) })
}
private func checkNotCredential(_ node: AXUIElement?, readAX: (AXUIElement, String) -> CFTypeRef?) throws {
    try withoutActuallyEscaping(readAX) { try axCheck(credentialSheet(containing: node, axCredentialProbe($0)) == nil, credentialSheetRefusal) }
}
/// Secure focus refuses on every call. With `full`, the focused element must also sit outside a credential sheet (or a modal
/// one on the focused window) and, for background input, inside the window the caller observed.
private func checkFocusedTextInput(_ session: Session, readAX: (AXUIElement, String) -> CFTypeRef?, full: Bool = false) throws {
    let appElement = AXUIElementCreateApplication(session.app.processIdentifier)
    var found: AXUIElement?
    for root in [session.root, appElement] {
        if let focused = element(readAX(root, kAXFocusedUIElementAttribute)) {
            if secureField(focused, readAX: readAX) { throw ToolError("mac-cu cannot send keyboard input to a focused secure text field.") }
            found = found ?? focused
        }
    }
    guard full else { return }
    try checkNotCredential(found, readAX: readAX)
    try withoutActuallyEscaping(readAX) { ra in
        let probe = axCredentialProbe(ra)
        if let w = element(ra(session.root, kAXFocusedWindowAttribute)) {
            try axCheck(!([w] + probe.children(w)).contains { isCredentialSheet($0, probe) }, credentialSheetRefusal)
        }
    }
    guard realDesktopInput == nil, let observed = session.stateWindow else { return }
    let inWindow = found.map { belongsToWindow($0, observed) } ?? (frontWindow(of: session) == observed)
    if !inWindow { throw ToolError("Keyboard focus left the window read by get_app_state. Read it again before typing.", stale: true) }
}
func attribute(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    if name == kAXValueAttribute, secureField(el) { return nil }
    return rawAXAttribute(el, name)
}
private func axText(_ value: CFTypeRef?) -> String? {
    guard let raw = value else { return nil }
    let scalar = CFGetTypeID(raw) == CFNumberGetTypeID() || CFGetTypeID(raw) == CFBooleanGetTypeID()
    guard let text = raw as? String ?? (scalar ? "\(raw)" : nil) else { return nil }
    let clean = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    return clean.isEmpty ? nil : (clean.count > 160 ? String(clean.prefix(160)) + "…" : clean)
}
func string(_ el: AXUIElement, _ name: String) -> String? { axText(attribute(el, name)) }
func flag(_ el: AXUIElement, _ name: String) -> Bool? { (attribute(el, name) as? NSNumber)?.boolValue }
func children(_ el: AXUIElement) -> [AXUIElement] { attribute(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func axRole(_ n: AXUIElement) -> String? { string(n, kAXRoleAttribute) }
func element(_ raw: CFTypeRef?) -> AXUIElement? { raw.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil } }
/// Input events and AX writes sent so far; act compares it around a failed step to tell refused from partial.
private(set) var desktopEffects = 0
@discardableResult func axSet(_ n: AXUIElement, _ name: String, _ v: CFTypeRef) -> AXError { desktopEffects += 1; return AXUIElementSetAttributeValue(n, name as CFString, v) }
@discardableResult func axPerform(_ n: AXUIElement, _ a: String) -> AXError { desktopEffects += 1; return AXUIElementPerformAction(n, a as CFString) }
func axCheck(_ ok: Bool, _ msg: @autoclosure () -> String) throws { if !ok { throw ToolError(msg()) } }
func check(_ err: AXError, _ what: String) throws { try axCheck(err == .success, "\(what) failed (AXError \(err.rawValue)).") }
func axNeed<T>(_ v: T?, _ msg: @autoclosure () -> String) throws -> T { guard let v else { throw ToolError(msg()) }; return v }

func ancestor(_ node: AXUIElement?, limit: Int, matching pred: (AXUIElement) -> Bool) -> AXUIElement? {
    var cur = node
    for _ in 0..<limit { guard let c = cur else { return nil }; if pred(c) { return c }; cur = element(attribute(c, kAXParentAttribute)) }
    return nil
}
func actionNames(_ el: AXUIElement) -> [String] { var n: CFArray?; AXUIElementCopyActionNames(el, &n); return n as? [String] ?? [] }
func actionLabel(_ a: String) -> String { a.hasPrefix("AX") ? String(a.dropFirst(2)) : a.hasPrefix("Name:") ? String(a.dropFirst(5).prefix { $0 != "\n" }) : a }
func isSettable(_ el: AXUIElement, _ name: String) -> Bool {
    var s = DarwinBoolean(false); return AXUIElementIsAttributeSettable(el, name as CFString, &s) == .success && s.boolValue
}
func frame(_ el: AXUIElement) -> CGRect? {
    var o = CGPoint.zero, sz = CGSize.zero
    guard let p = attribute(el, kAXPositionAttribute), let s = attribute(el, kAXSizeAttribute),
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: o, size: sz)
}
func focus(_ el: AXUIElement) {
    if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(axRole(el) ?? ""), isSettable(el, kAXFocusedAttribute) {
        axSet(el, kAXFocusedAttribute, kCFBooleanTrue)
    }
}
private func quotedTitles(_ items: [AXUIElement]) -> String { items.compactMap { string($0, kAXTitleAttribute) }.map { "\"\($0)\"" }.joined(separator: ", ") }
private func windowHeader(_ w: AXUIElement, _ s: Session) -> String { "Window: \"\(string(w, kAXTitleAttribute) ?? "")\", App: \(s.name)." }
private func stripApp(_ s: String) -> String { s.hasSuffix(".app") ? String(s.dropLast(4)) : s }
private func ptStr(_ pt: CGPoint) -> String { "(\(Int(pt.x)), \(Int(pt.y)))" }

// MARK: - Apps

typealias RenderedLine = (id: Int, parentID: Int?, line: String)
/// Fills numbers that left the tree, so `elements[number]` stays aligned with element numbers.
private let missingElement = AXUIElementCreateApplication(-1)

final class Session {
    let app: NSRunningApplication, pid: pid_t, root: AXUIElement
    var stateRevision = UUID(), stateWindow: AXUIElement?, stateBounds: CGRect?, opened: Date?, screenshotScale: CGFloat = 1
    /// Element numbers stay the same across reads of one window; a different window numbers from 0 again.
    var elementByID: [Int: AXUIElement] = [:], nextElementID = 0, numberedWindow: AXUIElement?
    /// The canonical tree last shown to each MCP client; act sends changes against that client's baseline.
    var lastRenderedByClient: [UUID: (window: AXUIElement?, lines: [RenderedLine])] = [:]
    struct NumberingState {
        let elementByID: [Int: AXUIElement], nextElementID: Int, numberedWindow: AXUIElement?
        let lastRenderedByClient: [UUID: (window: AXUIElement?, lines: [RenderedLine])]
        let stateRevision: UUID, stateWindow: AXUIElement?, stateBounds: CGRect?
    }
    func saveNumbering() -> NumberingState {
        NumberingState(elementByID: elementByID, nextElementID: nextElementID, numberedWindow: numberedWindow,
                       lastRenderedByClient: lastRenderedByClient, stateRevision: stateRevision, stateWindow: stateWindow, stateBounds: stateBounds)
    }
    func restoreNumbering(_ saved: NumberingState) {
        (elementByID, nextElementID, numberedWindow, lastRenderedByClient) = (saved.elementByID, saved.nextElementID, saved.numberedWindow, saved.lastRenderedByClient)
        (stateRevision, stateWindow, stateBounds) = (saved.stateRevision, saved.stateWindow, saved.stateBounds)
    }
    var elements: [AXUIElement] {
        get { (0..<((elementByID.keys.max() ?? -1) + 1)).map { elementByID[$0] ?? missingElement } }
        set {
            elementByID = [:]; for (i, e) in newValue.enumerated() where !CFEqual(e, missingElement) { elementByID[i] = e }
            nextElementID = max(nextElementID, newValue.count)
        }
    }
    /// Screenshots with verified geometry, per MCP client (newest last, at most 16). `issuedCaptureID` is the latest read's.
    struct Capture { let id: String, window: AXUIElement, revision: UUID, bounds: CGRect, scale: CGFloat }
    var captures: [UUID: [Capture]] = [:], issuedCaptureID: String?
    func recordCapture(client: UUID, window: AXUIElement, bounds: CGRect) -> String {
        let id = UUID().uuidString, list = (captures[client] ?? []) + [Capture(id: id, window: window, revision: stateRevision, bounds: bounds, scale: screenshotScale)]
        captures[client] = Array(list.suffix(16)); return id
    }
    var name: String { app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)" }
    init(app: NSRunningApplication) {
        self.app = app; pid = resolvedPid(app); root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 3); axSet(root, "AXManualAccessibility", kCFBooleanTrue)
    }
}
var sessions: [pid_t: Session] = [:]

func resolvedPid(_ app: NSRunningApplication) -> pid_t {
    guard app.processIdentifier <= 0, let path = app.executableURL?.resolvingSymlinksInPath().path else { return app.processIdentifier }
    var pids = [pid_t](repeating: 0, count: 16384), buf = [CChar](repeating: 0, count: 4096)
    let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    for pid in pids.prefix(max(count, 0)) where pid > 0 {
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, String(cString: buf) == path { return pid }
    }
    return app.processIdentifier
}
func identity(_ app: NSRunningApplication) -> AppIdentity {
    AppIdentity(localizedName: app.localizedName, bundleIdentifier: app.bundleIdentifier,
                bundleName: app.bundleURL?.deletingPathExtension().lastPathComponent,
                executableName: app.executableURL?.lastPathComponent, regular: app.activationPolicy == .regular)
}
func matches(_ app: NSRunningApplication, _ wanted: String) -> Bool { identity(app).matches(wanted) }
func applicationURL(_ wanted: String) -> URL? {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: wanted) { return url }
    for folder in ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"] {
        for item in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where item.hasSuffix(".app") {
            let path = folder + "/" + item
            if [item, FileManager.default.displayName(atPath: path)].contains(where: { stripApp($0).lowercased() == wanted }) { return URL(fileURLWithPath: path) }
        }
    }
    return nil
}
private func checkProtectedApp(_ app: NSRunningApplication) throws {
    try checkProtectedTarget(name: app.localizedName ?? "", bundleID: app.bundleIdentifier)
    for alias in [app.bundleURL?.deletingPathExtension().lastPathComponent, app.executableURL?.lastPathComponent].compactMap({ $0 }) {
        try checkProtectedTarget(name: alias, bundleID: nil)
    }
}
func session(for name: String) throws -> Session {
    try checkProtectedTarget(name: name, bundleID: nil)
    let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    try axCheck(!wanted.isEmpty, "Give the app name, for example \"Calculator\".")
    let apps = DispatchQueue.main.sync { NSWorkspace.shared.runningApplications }
    let visible = apps.filter { [.regular, .accessory].contains($0.activationPolicy) }
    let matched: NSRunningApplication?
    switch matchApp(visible.map(identity), wanted: wanted) {
    case .none: matched = nil
    case .one(let index): matched = visible[index]
    case .ambiguous(let indices):
        let ids = indices.compactMap { visible[$0].bundleIdentifier }.sorted().joined(separator: ", ")
        throw ToolError("Multiple running apps match \(name). Use the intended bundle ID: \(ids).")
    }
    let running = matched != nil, app: NSRunningApplication
    if let existing = matched {
        try checkProtectedApp(existing)
        try approve(existing.localizedName ?? name, bundleID: existing.bundleIdentifier); app = existing
    } else {
        let names = apps.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName).sorted()
        let url = try axNeed(applicationURL(wanted), "No app named \"\(name)\". Running apps: \(names.joined(separator: ", ")).")
        let bundle = Bundle(url: url)
        try checkProtectedTarget(name: url.deletingPathExtension().lastPathComponent, bundleID: bundle?.bundleIdentifier)
        if let executableName = bundle?.executableURL?.lastPathComponent {
            try checkProtectedTarget(name: executableName, bundleID: nil)
        }
        try approve(stripApp(FileManager.default.displayName(atPath: url.path)), bundleID: bundle?.bundleIdentifier)
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = false
        var launched: NSRunningApplication?; let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { launched = $0; _ = $1; done.signal() }
        _ = done.wait(timeout: .now() + 15)
        app = try axNeed(launched, "Could not open \(url.lastPathComponent).")
        if let expectedID = bundle?.bundleIdentifier {
            try axCheck(app.bundleIdentifier == expectedID, "The launched app does not match the approved bundle ID.")
        }
    }
    try checkProtectedApp(app)
    try axCheck(!app.isTerminated, "The approved app exited before mac-cu could use it.")
    let pid = resolvedPid(app)
    try axCheck(pid > 0, "mac-cu could not identify the approved app's process.")
    if running, let cached = sessions[pid], !cached.app.isTerminated,
       cached.app.bundleIdentifier == app.bundleIdentifier, cached.app.launchDate == app.launchDate { return cached }
    let created = Session(app: app); if !running { created.opened = Date() }; sessions[pid] = created; return created
}

func statusItems(of s: Session) -> [AXUIElement] { element(attribute(s.root, kAXExtrasMenuBarAttribute)).map { children($0).filter { axRole($0) == kAXMenuBarItemRole } } ?? [] }
func statusPopover(in items: [AXUIElement]) -> AXUIElement? { items.lazy.compactMap { children($0).first { axRole($0) == kAXPopoverRole } }.first }
func menuItems(_ node: AXUIElement) -> [AXUIElement] { children(node).flatMap { axRole($0) == "AXMenu" ? children($0) : [$0] } }

func frontWindow(of s: Session) -> AXUIElement? {
    while true {
        let items = statusItems(of: s)
        if let w = statusPopover(in: items)
            ?? [kAXFocusedWindowAttribute, kAXMainWindowAttribute].lazy.compactMap({ element(attribute(s.root, $0)) }).first
            ?? (attribute(s.root, kAXWindowsAttribute) as? [AXUIElement])?.first { return w }
        guard items.isEmpty, let opened = s.opened, Date().timeIntervalSince(opened) < 5 else { return nil }
        usleep(100_000)
    }
}
func resolveMenu(_ path: [String], session: Session) throws -> AXUIElement {
    var node = try axNeed(element(attribute(session.root, kAXMenuBarAttribute)), "\(session.name) has no menu bar.")
    for title in path {
        let items = menuItems(node)
        node = try axNeed(items.first { string($0, kAXTitleAttribute)?.lowercased() == title.lowercased() }, "No menu item \"\(title)\". Items here: \(quotedTitles(items)).")
    }
    return node
}

// MARK: - State & capture

/// Roles whose only action is Press; their lines omit `[Press]`, and `[]` marks one without any action.
let impliedPressRoles: Set<String> = ["AXButton", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXPopUpButton"]
struct TreeRow { let node: AXUIElement, indent: Int, parent: Int?, body: String }

/// `parent` is the index in `rows` of the nearest shown ancestor.
func render(_ node: AXUIElement, indent: Int = 0, depth: Int = 0, parent: Int? = nil, includeChildren: Bool = true, rows: inout [TreeRow]) {
    guard depth < maxDepth, rows.count < maxElements else { return }
    let rawRole = rawAXAttribute(node, kAXRoleAttribute), rawSubrole = rawAXAttribute(node, kAXSubroleAttribute)
    let secure = secureField(role: rawRole as? String, subrole: rawSubrole as? String)
    let role = axText(rawRole) ?? "AXUnknown", subrole = axText(rawSubrole)
    let title = secure ? nil : string(node, kAXTitleAttribute)
    let fields: [(String, String?)] = secure ? [("value", "[REDACTED:secure_field]")] : [
        ("id", string(node, kAXIdentifierAttribute)),
        ("desc", string(node, kAXDescriptionAttribute).flatMap { $0 == title ? nil : $0 }),
        ("value", role == "AXScrollBar" ? nil : axText(rawAXAttribute(node, kAXValueAttribute)).flatMap { $0 == title ? nil : $0 }),
        ("placeholder", string(node, kAXPlaceholderValueAttribute))]
    let actions = actionNames(node).filter { !quietActions.contains($0) }
    var childIndent = indent, childParent = parent
    if title != nil || fields.contains(where: { $0.1 != nil }) || !actions.isEmpty || !containerRoles.contains(role) {
        let sub = subrole.map { "/" + $0.dropFirst(2) } ?? ""
        var parts = [String(role.dropFirst(2)) + sub] + (title.map { ["\"\($0)\""] } ?? [])
            + fields.compactMap { k, v in v.map { "\(k)=\"\($0)\"" } }
        if !impliedPressRoles.contains(role) { if !actions.isEmpty { parts.append("[" + actions.map(actionLabel).joined(separator: ",") + "]") } }
        else if actions != ["AXPress"] { parts.append("[" + actions.map(actionLabel).joined(separator: ",") + "]") }
        parts += [(kAXEnabledAttribute, false, "disabled"), (kAXFocusedAttribute, true, "focused"), (kAXSelectedAttribute, true, "selected")]
            .compactMap { flag(node, $0.0) == $0.1 ? $0.2 : nil }
        if !secure, isSettable(node, kAXValueAttribute) { parts.append("editable") }
        rows.append(TreeRow(node: node, indent: indent, parent: parent, body: parts.joined(separator: " ")))
        childIndent += 1; childParent = rows.count - 1
    }
    if includeChildren, !secure { children(node).forEach { render($0, indent: childIndent, depth: depth + 1, parent: childParent, rows: &rows) } }
}

/// Keeps the number of each element already numbered in the same window; new elements get new numbers.
private func number(_ rows: [TreeRow], window: AXUIElement?, session s: Session) -> [Int] {
    let same = window.map { w in s.numberedWindow.map { CFEqual($0, w) } ?? false } ?? (s.numberedWindow == nil)
    var reuse: [AXUIElement: Int] = [:], map: [Int: AXUIElement] = [:]
    if same { for (id, e) in s.elementByID { reuse[e] = id } }
    else { s.nextElementID = 0; s.lastRenderedByClient.removeAll() }
    let ids = rows.map { row -> Int in
        let id = reuse.removeValue(forKey: row.node) ?? { defer { s.nextElementID += 1 }; return s.nextElementID }()
        map[id] = row.node; return id
    }
    s.elementByID = map; s.numberedWindow = window; return ids
}

private func shortLine(_ line: String) -> String {
    let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 2).map(String.init)
    guard parts.count > 1 else { return "" }
    guard parts.count > 2, parts[2].hasPrefix("\""), let end = parts[2].dropFirst().firstIndex(of: "\"") else { return parts[1] }
    return parts[1] + " " + parts[2][...end]
}

/// Changed lines from `old` to `new`, or nil when kept elements changed order (a delta cannot show that).
private func treeChanges(from old: [RenderedLine], to new: [RenderedLine]) -> [String]? {
    let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), now = Set(new.map(\.id))
    guard new.map(\.id).filter({ before[$0] != nil }) == old.map(\.id).filter(now.contains) else { return nil }
    var out: [String] = []
    for l in new {
        let text = l.line.trimmingCharacters(in: .whitespaces), place = l.parentID.map { " (in \($0))" } ?? " (top level)"
        if let o = before[l.id] {
            if o.line != l.line || o.parentID != l.parentID { out.append("~ " + text + (o.parentID != l.parentID ? place : "")) }
        } else { out.append("+ " + text + (l.parentID.map { " (in \($0))" } ?? "")) }
    }
    return out + old.filter { !now.contains($0.id) }.map { "- \($0.id) " + shortLine($0.line) }
}

func state(of session: Session, screenshot: Bool, guides: Bool = false) throws -> [[String: Any]] {
    try state(of: session, screenshot: screenshot, guides: guides, delta: false, commit: false)
}

/// `commit` records the tree as shown to the agent. `delta` sends only the changes since that tree
/// when the window is the same and the changes are few; otherwise the full tree.
/// A nonempty `query` keeps only lines whose text (role, title, desc, value, id) contains it, case-insensitively.
func state(of session: Session, screenshot: Bool, guides: Bool, delta: Bool, commit: Bool, query: String = "") throws -> [[String: Any]] {
    let window = frontWindow(of: session), q = query.lowercased()
    (session.stateRevision, session.stateWindow, session.stateBounds, session.issuedCaptureID) = (UUID(), window, window.flatMap(frame), nil)
    var rows: [TreeRow] = []
    if let window { render(window, rows: &rows) }
    let windowCount = rows.count
    statusItems(of: session).forEach { render($0, includeChildren: false, rows: &rows) }
    let ids = number(rows, window: window, session: session)
    let rendered: [RenderedLine] = zip(rows, ids).map { r, id in
        (id, r.parent.map { ids[$0] }, String(repeating: "  ", count: r.indent) + "\(id) " + r.body)
    }
    var lines = rendered.map(\.line)
    let clientID = currentSession?.activityID
    let shown: (window: AXUIElement?, lines: [RenderedLine]) = clientID.flatMap { session.lastRenderedByClient[$0] } ?? (nil, [])
    if commit, let clientID { session.lastRenderedByClient[clientID] = (window, rendered) }
    let kept = q.isEmpty ? Array(rendered.indices) : rendered.indices.filter { rendered[$0].line.lowercased().contains(q) }
    let queryLine = kept.isEmpty ? "No element matches \"\(query)\". Read without query for the full tree."
        : "\(kept.count) of \(rows.count) elements match \"\(query)\"; their numbers work in act."
    guard let window else {
        if !q.isEmpty { return [["type": "text", "text": ([queryLine] + kept.map { lines[$0].trimmingCharacters(in: .whitespaces) }).joined(separator: "\n")]] }
        let menus = element(attribute(session.root, kAXMenuBarAttribute)).map(menuItems) ?? []
        let hdr = lines.isEmpty
            ? "App: \(session.name) has no window. Use a menu action to open one, for example {\"type\": \"menu\", \"path\": [\"File\", \"New\"]}. Menus: \(quotedTitles(menus))."
            : "App: \(session.name) has no window. Use a numbered status item with act."
        return [["type": "text", "text": ([hdr] + lines).joined(separator: "\n")]]
    }
    var header = [windowHeader(window, session), "\(rows.count) elements. Use these numbers in act; they stay the same while this window is in front. Button, MenuItem, CheckBox, RadioButton and PopUpButton take Press unless [actions] or [] are shown."]
    let cut = rows.count >= maxElements ? ["The tree was cut at \(maxElements) elements."] : []
    header += cut
    if delta, !guides, let before = shown.window, CFEqual(before, window), let changes = treeChanges(from: shown.lines, to: rendered),
       changes.count <= max(4, Int(Double(rendered.count) * 0.40)) {
        let short = [windowHeader(window, session)] + cut
            + (changes.isEmpty ? ["No change."] : ["Changes (other numbers stay valid; get_app_state or tree:\"full\" gives full tree):"] + changes)
        if short.joined(separator: "\n").count < (header + lines).joined(separator: "\n").count { (header, lines) = (short, []) }
    }
    let bounds = session.stateBounds ?? .zero, frames: [CGRect?] = guides ? rows.prefix(windowCount).map { frame($0.node) } : []
    let allBoxes = guideBoxes(frames, within: bounds, numbers: Array(ids.prefix(windowCount))), boxes = Array(allBoxes.prefix(maxGuideBoxes))
    let shot = screenshot ? captureWindow(session: session, window: window, guides: guides ? boxes : nil) : nil, jpeg = shot?.jpeg
    if let shot, shot.verified, let clientID, let bounds = session.stateBounds {
        session.issuedCaptureID = session.recordCapture(client: clientID, window: window, bounds: bounds)
    }
    if guides {
        if jpeg == nil { session.screenshotScale = 1; header.append("@x,y w×h are window points from the top left.") }
        for (i, r) in frames.enumerated() where r != nil { lines[i] += guideSuffix(pixelRect(r!, window: bounds, scale: session.screenshotScale)) }
        if allBoxes.count > maxGuideBoxes { header.append("Boxes (on the picture and on the window) for the first \(maxGuideBoxes) elements.") }
        if modes()["show"] != "off" { showGuides(boxes, pid: session.pid) }
    }
    if !q.isEmpty { header[1] = queryLine; lines = kept.map { lines[$0].trimmingCharacters(in: .whitespaces) } }
    var text = (header + lines).joined(separator: "\n")
    guard screenshot else { return [["type": "text", "text": text]] }
    guard let jpeg else { return [["type": "text", "text": text], ["type": "text", "text": noScreenshot("No screenshot: the window was not found for a picture.")]] }
    text += "\nScreenshot: x and y for click_at and drag are pixels of this picture, from its top left" + (guides ? ", and the @x,y w×h of the tree are its pixels." : ".")
    return [["type": "text", "text": text], ["type": "image", "data": jpeg, "mimeType": "image/jpeg"]]
}

private func windowList(_ option: CGWindowListOption, pid: pid_t) -> [[String: Any]] {
    (CGWindowListCopyWindowInfo(option, kCGNullWindowID) as? [[String: Any]] ?? []).filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid }
}
private func windowBounds(_ info: [String: Any]) -> CGRect? { (info[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }

private let axWindowID = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
    .map { unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self) }

func capture(session: Session, window: AXUIElement, guides: [GuideBox]? = nil) -> String? {
    captureWindow(session: session, window: window, guides: guides)?.jpeg
}
/// The CG window is the AX window's own CGWindowID, else the single same-process window with identical bounds; never an
/// unrelated window. `verified` means its CG bounds equal the AX frame, so picture pixels map onto the window.
func captureWindow(session: Session, window: AXUIElement, guides: [GuideBox]? = nil) -> (jpeg: String, verified: Bool)? {
    guard (try? checkProtectedApp(session.app)) != nil, let bounds = frame(window) else { return nil }
    let popover = axRole(window) == kAXPopoverRole
    let all = windowList(popover ? .optionOnScreenOnly : .optionAll, pid: session.pid)
    var cgID = kCGNullWindowID; _ = axWindowID?(window, &cgID)
    let sameBounds = all.filter { (popover || ($0[kCGWindowLayer as String] as? Int) == 0) && windowBounds($0) == bounds }
    let target = (cgID == kCGNullWindowID ? nil : all.first { $0[kCGWindowNumber as String] as? CGWindowID == cgID })
        ?? (sameBounds.count == 1 ? sameBounds.first : nil)
    guard let target, let number = target[kCGWindowNumber as String] as? Int, let winFrame = windowBounds(target) else { return nil }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("mac-cu-\(getpid())-window.png")
    defer { try? FileManager.default.removeItem(at: file) }
    guard shell("/usr/sbin/screencapture", ["-l", String(number), "-x", "-o", "-t", "png", file.path], timeout: 5).status == 0,
          let image = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let size = popover ? bounds.size : winFrame.size, scale = min(1, 1280 / max(size.width, 1)); session.screenshotScale = scale
    return (try? jpegBase64(image, size: CGSize(width: size.width * scale, height: size.height * scale),
                            guides: guides?.map { GuideBox(number: $0.number, rect: pixelRect($0.rect, window: bounds, scale: scale)) }))
        .map { ($0, winFrame == bounds) }
}

// MARK: - Input events

let namedKeys: [String: CGKeyCode] = [
    "return": 36, "enter": 76, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
    "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
]
let characterKeys = Dictionary(uniqueKeysWithValues: "asdfhgzxcv·bqweryt123465=97-80]ou[ip·lj'k;\\,/nm.··`"
    .enumerated().filter { $0.element != "·" }.map { ($0.element, CGKeyCode($0.offset)) })
let modifierFlags: [String: CGEventFlags] = [
    "cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "alt": .maskAlternate,
    "option": .maskAlternate, "opt": .maskAlternate, "ctrl": .maskControl, "control": .maskControl, "fn": .maskSecondaryFn,
]
let setWindowLocation = dlsym(dlopen(nil, RTLD_NOW), "CGEventSetWindowLocation")
    .map { unsafeBitCast($0, to: (@convention(c) (CGEvent, CGPoint) -> Void).self) }

func deliver(_ event: CGEvent, to pid: pid_t) throws {
    if let owner = realDesktopInput { try owner.post(event); desktopEffects += 1; return }
    if event.type != .keyDown && event.type != .keyUp,
       let win = windowList(.optionOnScreenOnly, pid: pid).first(where: { windowBounds($0)?.contains(event.location) == true }),
       let number = win[kCGWindowNumber as String] as? Int64, let bounds = windowBounds(win) {
        event.setIntegerValueField(CGEventField(rawValue: 51)!, value: number)
        setWindowLocation?(event, CGPoint(x: event.location.x - bounds.minX, y: event.location.y - bounds.minY))
    }
    event.postToPid(pid); desktopEffects += 1
}
func postKey(_ code: CGKeyCode, character: String?, flags: CGEventFlags, pid: pid_t) throws {
    for down in [true, false] {
        guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
        ev.flags = flags; if let u = character.map({ Array($0.utf16) }) { ev.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
        try deliver(ev, to: pid); usleep(8_000)
    }
}
func pressKey(_ combo: String, pid: pid_t) throws {
    var parts = combo.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
    if combo.hasSuffix("++") || combo == "+" { parts = parts.filter { !$0.isEmpty } + ["+"] }
    let key = try axNeed(parts.popLast().flatMap { $0.isEmpty ? nil : $0 }, "No key in \"\(combo)\".")
    var flags = CGEventFlags(); for name in parts { flags.insert(try axNeed(modifierFlags[name.lowercased()], "Unknown modifier \"\(name)\".")) }
    if let code = namedKeys[key.lowercased()] { try postKey(code, character: nil, flags: flags, pid: pid) }
    else if key.count == 1, let ch = key.lowercased().first { try postKey(characterKeys[ch] ?? 0, character: key, flags: flags, pid: pid) }
    else { throw ToolError("Unknown key \"\(key)\". Use a character or one of: \(namedKeys.keys.sorted().joined(separator: ", ")).") }
}
private func typeText(_ text: String, pid: pid_t, checkFocus: () throws -> Void) throws {
    for ch in text {
        try checkFocus()
        let nl = ch == "\n"
        try postKey(nl ? 36 : (characterKeys[Character(ch.lowercased())] ?? 0), character: nl ? nil : String(ch), flags: ch.isUppercase ? .maskShift : [], pid: pid)
    }
}
func frontmostPID() -> pid_t? {
    var pid: pid_t = 0
    if let app = element(attribute(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute)), AXUIElementGetPid(app, &pid) == .success { return pid }
    return NSWorkspace.shared.frontmostApplication?.processIdentifier
}
func showCursor(at pt: CGPoint, pid: pid_t) { tellOverlay("mac-cu-cursor", pid: pid, ["x": pt.x, "y": pt.y]) }
func showCursor(on node: AXUIElement, pid: pid_t) { if let b = frame(node) { showCursor(at: CGPoint(x: b.midX, y: b.midY), pid: pid) } }

private func postMouse(_ type: CGEventType, at pt: CGPoint, button: CGMouseButton = .left, clicks: Int? = nil, pid: pid_t) throws {
    if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: button) {
        if let clicks { ev.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        try deliver(ev, to: pid)
    }
    usleep(15_000)
}
func postDrag(from s: CGPoint, to e: CGPoint, pid: pid_t) throws {
    try postMouse(.leftMouseDown, at: s, pid: pid)
    for i in 1...10 { let t = CGFloat(i) / 10; try postMouse(.leftMouseDragged, at: CGPoint(x: s.x + (e.x - s.x) * t, y: s.y + (e.y - s.y) * t), pid: pid) }
    try postMouse(.leftMouseUp, at: e, pid: pid)
}
func postClick(at pt: CGPoint, count: Int, right: Bool, pid: pid_t) throws {
    let types: [CGEventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
    for c in 1...max(count, 1) { for t in types { try postMouse(t, at: pt, button: right ? .right : .left, clicks: c, pid: pid) } }
}

// MARK: - Actions & act

func run(_ action: [String: Any], session: Session, readAX: (AXUIElement, String) -> CFTypeRef? = rawAXAttribute) throws -> String {
    let type = try axNeed(action.str("type"), "Each action needs a \"type\".")
    let pid = session.pid, count = action["count"] as? Int ?? 1, right = action.str("button") == "right"
    func req(_ k: String) throws -> String { try axNeed(action.str(k), "\(type) needs \"\(k)\".") }
    func target(cursor: Bool = true) throws -> (Int, AXUIElement) {
        let i = try axNeed(action["element"] as? Int, "\(type) needs \"element\".")
        let node = try axNeed(session.elementByID[i], "No element \(i) in the latest tree of \(session.name). Call get_app_state.")
        try checkNotCredential(node, readAX: readAX)
        if cursor { showCursor(on: node, pid: pid) }; return (i, node)
    }
    func screenPoint(_ xk: String, _ yk: String) throws -> CGPoint {
        guard let x = action.dbl(xk), let y = action.dbl(yk) else { throw ToolError("\(type) needs \"\(xk)\" and \"\(yk)\".") }
        let front = try axNeed(frontWindow(of: session), "\(session.name) has no window."), b = try axNeed(frame(front), "\(session.name) has no window.")
        // Background coordinates belong to the window the caller read; foreground input is checked by its focus owner.
        if realDesktopInput == nil, session.stateWindow != front || session.stateBounds != b {
            throw ToolError("The window read by get_app_state is gone, changed or moved. Read it again before using coordinates.", stale: true)
        }
        let pt = CGPoint(x: b.minX + x / session.screenshotScale, y: b.minY + y / session.screenshotScale)
        try axCheck(b.contains(pt), "(\(Int(x)), \(Int(y))) is outside the window.")
        let probe = axCredentialProbe(), hosts = ([front] + children(front)).filter { isCredentialSheet($0, probe) }
        try axCheck(credentialSheet(containing: hitElement(session.root, at: pt), probe) == nil && !hosts.contains { frame($0)?.contains(pt) == true },
                    credentialSheetRefusal)
        return pt
    }
    switch type {
    case "click":
        let (i, node) = try target(); if !right { focus(node) }
        let avail = actionNames(node), acts = right ? ["AXShowMenu"] : (count == 1 ? ["AXPress", "AXConfirm", "AXPick", "AXOpen"] : [])
        if let name = acts.first(where: { avail.contains($0) && axPerform(node, $0) == .success }) { return "click \(i): \(name)" }
        if count == 1 && !right && !isSettable(node, kAXValueAttribute),
           let row = ancestor(node, limit: 4, matching: { axRole($0) == "AXRow" }),
           isSettable(row, kAXSelectedAttribute), axSet(row, kAXSelectedAttribute, kCFBooleanTrue) == .success { return "click \(i): AXSelected on its row" }
        let b = try axNeed(frame(node), "Element \(i) has no position to click."), pt = CGPoint(x: b.midX, y: b.midY)
        try postClick(at: pt, count: count, right: right, pid: pid); return "click \(i): mouse events at \(ptStr(pt))"
    case "set_value":
        let (i, node) = try target(cursor: false)
        try axCheck(!secureField(node), "mac-cu cannot set values in secure text fields.")
        showCursor(on: node, pid: pid); focus(node)
        try check(axSet(node, kAXValueAttribute, try req("text") as CFString), "set_value \(i)"); return "set_value \(i)"
    case "type_text":
        let text = try req("text"); try checkFocusedTextInput(session, readAX: readAX, full: true)
        try typeText(text, pid: pid) { try checkFocusedTextInput(session, readAX: readAX) }
        return "type_text"
    case "press_key":
        let key = try req("key")
        try checkFocusedTextInput(session, readAX: readAX, full: true)
        try pressKey(key, pid: pid)
        return "press_key \(key)"
    case "select_text":
        let (i, node) = try target(cursor: false), wanted = try req("text")
        try axCheck(!secureField(node), "mac-cu cannot read or select text in secure text fields.")
        guard let whole = attribute(node, kAXValueAttribute) as? String, let found = whole.range(of: wanted) else {
            throw ToolError("Element \(i) does not contain \"\(wanted)\".")
        }
        var range = CFRange(location: whole.utf16.distance(from: whole.startIndex, to: found.lowerBound), length: wanted.utf16.count)
        focus(node); try check(axSet(node, kAXSelectedTextRangeAttribute, AXValueCreate(.cfRange, &range)!), "select_text \(i)")
        return "select_text \(i)"
    case "scroll":
        let (i, node) = try target()
        return "scroll \(i): " + (try scroll(node, direction: (action.str("direction") ?? "down").lowercased(), pages: max(action.dbl("pages") ?? 1, 0.1), pid: pid))
    case "perform":
        let (i, node) = try target(), name = try req("action")
        let full = actionNames(node).first { $0 == name || actionLabel($0) == name } ?? name
        try check(axPerform(node, full), "\(full) on \(i)"); return "perform \(i): \(full)"
    case "menu":
        let path = try axNeed((action["path"] as? [String]).flatMap { $0.isEmpty ? nil : $0 }, "menu needs \"path\".")
        let joined = path.joined(separator: " > ")
        try check(axPerform(try resolveMenu(path, session: session), kAXPressAction), "menu \(joined)"); return "menu " + joined
    case "click_at":
        let pt = try screenPoint("x", "y"); showCursor(at: pt, pid: pid)
        try postClick(at: pt, count: count, right: right, pid: pid); return "click_at \(ptStr(pt)) on screen"
    case "drag":
        let s = try screenPoint("x", "y"), e = try screenPoint("to_x", "to_y"); showCursor(at: e, pid: pid)
        try postDrag(from: s, to: e, pid: pid); return "drag \(ptStr(s)) -> \(ptStr(e)) on screen"
    case "wait":
        let sec = min(max(action.dbl("seconds") ?? 1, 0), 10), until = ProcessInfo.processInfo.systemUptime + sec
        while let held = realDesktopInput {
            try held.validate(); let rem = until - ProcessInfo.processInfo.systemUptime
            if rem <= 0 { return "wait \(sec)s" }; usleep(useconds_t(min(rem, 0.1) * 1_000_000))
        }
        usleep(useconds_t(sec * 1_000_000)); return "wait \(sec)s"
    default: throw ToolError("Unknown action type \"\(type)\".")
    }
}

func scroll(_ node: AXUIElement, direction: String, pages: Double, pid: pid_t) throws -> String {
    let vert = direction == "up" || direction == "down", fwd = direction == "down" || direction == "right"
    try axCheck(vert || direction == "left" || direction == "right", "direction must be up, down, left or right.")
    if let area = ancestor(node, limit: 9, matching: { axRole($0) == "AXScrollArea" }),
       let bar = element(attribute(area, vert ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute)),
       let cur = (attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue, let vis = frame(area),
       let content = children(area).first(where: { axRole($0) != "AXScrollBar" }).flatMap(frame) {
        let hidden = vert ? content.height - vis.height : content.width - vis.width
        guard hidden > 1 else { return "nothing to scroll" }
        let step = (vert ? vis.height : vis.width) / hidden * pages, next = min(max(cur + (fwd ? step : -step), 0), 1)
        try check(axSet(bar, kAXValueAttribute, next as CFNumber), "scroll")
        return String(format: "scroll bar %.2f -> %.2f", cur, next)
    }
    let bounds = try axNeed(frame(node), "No scroll area and no position to scroll at.")
    let dist = Int32(((vert ? bounds.height : bounds.width) * 0.9 * pages).rounded()), amt = fwd ? -dist : dist
    let ev = try axNeed(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                wheel1: vert ? amt : 0, wheel2: vert ? 0 : amt, wheel3: 0), "Could not make a scroll event.")
    ev.location = CGPoint(x: bounds.midX, y: bounds.midY); try deliver(ev, to: pid); return "scroll wheel event"
}

private func activateApp(_ app: NSRunningApplication, root: AXUIElement, pid: pid_t) {
    axSet(root, kAXFrontmostAttribute, kCFBooleanTrue); app.activate()
    for _ in 0..<20 where frontmostPID() != pid { usleep(50_000) }
}
@discardableResult func restoreFrontApp(_ prev: NSRunningApplication) -> Bool {
    guard !prev.isTerminated else { return false }
    let front = prev.processIdentifier; activateApp(prev, root: AXUIElementCreateApplication(front), pid: front)
    if frontmostPID() != front, let url = prev.bundleURL {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        for _ in 0..<40 where frontmostPID() != front { usleep(50_000) }
    }
    return frontmostPID() == front
}
func bringToFront(_ s: Session, window: AXUIElement?) {
    if let window { axPerform(window, kAXRaiseAction) }; activateApp(s.app, root: s.root, pid: s.pid); usleep(300_000)
}
private func plainTree(_ s: Session) -> String? {
    let saved = s.saveNumbering(); defer { s.restoreNumbering(saved) }
    return try? state(of: s, screenshot: false)[0]["text"] as? String
}

private func verifiedText(_ verify: [String: Any], tree: String, before: String?, session: Session, window: AXUIElement, decorated: Bool) -> String {
    let header = windowHeader(window, session)
    if (decorated ? plainTree(session) ?? tree : tree) == before {
        return "\(header)\nNo change: the window is the same as before these actions (checked without a decision model)."
    }
    if tree.count < shortTree { return "Verify skipped: the tree is short.\n\n" + tree }
    do {
        let input = try windowState(source: verify.str("source") ?? "tree", tree: { tree },
                                    picture: { capture(session: session, window: window) }, text: verify.str("text"))
        let answers = try askDecide(questions: try decideQuestions(verify["questions"]), state: input.state,
                                    zone: input.zone, lossy: input.lossy, model: verify.str("model"))
        let lines = answers.map(\.line).joined(separator: "\n")
        let front = tree.split(separator: "\n").first { $0.hasPrefix("0 ") }.map { "Front: \($0)\n" } ?? ""
        return answers.allSatisfy(\.sure)
            ? "\(header)\n\(front)Verify:\n\(lines)\nThe tree is not shown. Call get_app_state before you use element numbers."
            : "Verify:\n\(lines)\nNot sure: the tree follows.\n\n" + tree
    } catch {
        let reason = (error as? ToolError)?.message ?? (error as? DecisionServiceError)?.message ?? "The decision request could not be completed."
        return "Verify failed: \(reason)\n\n" + tree
    }
}

func act(_ actions: [[String: Any]], session: Session, foreground asked: Bool, screenshot: Bool, guides: Bool = false,
         verify: [String: Any]? = nil, goal: String? = nil, chain: String? = nil,
         inputMode: String = modes()["input"] ?? "auto", admission: DesktopAttempt? = nil, fullTree: Bool = false) throws -> [String: Any] {
    try axCheck(session.pid != getpid(),
                "act does not operate mac-cu's own windows (it would stop mac-cu).")
    try axCheck(!((asked || chain != nil) && inputMode == "background"),
                "The user set mac-cu to the background only (`mac-cu --mode input=background`), so act does not use foreground. Tell the user what did not work in the background; the user can change the mode.")
    let client = try axNeed(currentSession, "Desktop input needs an active connection.")
    try guardDesktopAct(chain, session: session, owner: client)
    let foreground = asked || inputMode == "foreground" || chain != nil || desktopHold?.popover != nil
    let steps = modes()["show"] == "steps", pid = session.pid
    let previous = frontmostPID().flatMap(NSRunningApplication.init(processIdentifier:)), before = verify == nil ? nil : plainTree(session)
    let held = try foreground ? acquireDesktopFocus(session: session, owner: client, chain: chain, action: actions.first, admission: admission) : nil
    var log: [String] = [], failed: String?, completed = 0, returned = false, failedStale = false, failedChanged = false
    realDesktopInput = held; defer { realDesktopInput = nil; if !returned, let held { closeDesktopFocus(held) } }
    if held != nil { log.append("\(session.name) is in front for these actions.") }
    let shown = actions.filter { $0.str("type") != "wait" }; var number = 0
    for action in actions {
        let type = action.str("type")
        if steps && type != "wait" { number += 1; showStep("\(number)/\(shown.count) " + stepText(action, session: session), goal: goal, pid: pid) }
        let mark = desktopEffects
        do {
            try held?.validate(); log.append(try run(action, session: session)); completed += 1
            if let held, held.id != nil, type != "wait" { held.renew() }
            usleep(["set_value", "type_text", "select_text"].contains(type ?? "") ? 250_000 : 60_000)
        } catch let e as ToolError { failed = e.message; failedStale = e.stale; failedChanged = desktopEffects != mark; break }
    }
    if steps { showStep(failed == nil ? "끝 · 동작 \(shown.count)개" : "멈춤 · 동작이 실패함", goal: goal, pid: pid) }
    usleep(250_000); realDesktopInput = nil
    if let held {
        do { try held.validate() } catch { failed = failed ?? (error as? ToolError)?.message ?? "The foreground target changed." }
        if failed == nil, held.id == nil, held.statusItem != nil, let popover = statusPopover(in: statusItems(of: session)) {
            held.retainPopover(popover); log.append("The status popover stays in front for interaction.")
        } else if (failed != nil || held.id == nil) && !closeDesktopFocus(held) { log.append("Previous focus was not restored.") }
    } else if let previous, previous.processIdentifier != pid, frontmostPID() == pid {
        let name = previous.localizedName ?? "The previous app", back = restoreFrontApp(previous)
        log.append(back ? "\(name) is in front again." : "\(name) did not come back to the front.")
        if back && statusPopover(in: statusItems(of: session)) != nil && inputMode == "auto" {
            log.append("If the status popover closed, click the status item with foreground: true.")
        }
    }
    var content: [[String: Any]]
    // verify compares and may show the full tree or hide it when sure; clear this client's delta base so the next act never diffs against a pre-verify tree.
    if verify != nil, let clientID = currentSession?.activityID { session.lastRenderedByClient.removeValue(forKey: clientID) }
    var captureID: String?
    do {
        content = try state(of: session, screenshot: screenshot, guides: guides, delta: verify == nil && !fullTree, commit: verify == nil)
        captureID = session.issuedCaptureID
    } catch {
        failed = failed ?? "Could not read the resulting state: \(error)"
        if let held { closeDesktopFocus(held) }
        content = [["type": "text", "text": "Inspect state before repeating any actions."]]
    }
    if let verify, failed == nil, let window = frontWindow(of: session) {
        content[0]["text"] = verifiedText(verify, tree: content[0].str("text") ?? "", before: before, session: session, window: window, decorated: screenshot || guides)
    }
    var details: [String: Any] = ["completed": completed]
    if let captureID { details["capture_id"] = captureID }
    if failed != nil {
        details["skipped"] = max(0, actions.count - completed - 1); if completed < actions.count { details["failedStep"] = completed + 1 }
        log.append("Completed \(completed) of \(actions.count) steps; inspect any partial effect before retrying.")
    }
    if let held, desktopHold === held, let id = held.id, let deadline = held.deadline {
        let rem = max(0, Double(deadline.uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)) / 1e9
        details["chain"] = id; details["expiresInSeconds"] = rem; log.append("Foreground chain: \(id); expires in \(Int(rem)) seconds.")
    }
    content[0]["text"] = (log + (failed.map { ["Stopped: \($0)"] } ?? [])).joined(separator: "\n") + "\n\n" + (content[0].str("text") ?? "")
    var result: [String: Any] = ["content": content, "structuredContent": details]
    if failed != nil { result["isError"] = true }; returned = true
    // mac-cu does not read back the intended effect of a completed act, so success stays unverifiable.
    guard failed != nil else { return withEffect(result, .unverifiable) }
    if completed > 0 || failedChanged { return withEffect(result, .partial) }
    let app = session.app.bundleIdentifier ?? session.name, safe = failedStale && !foreground && admission == nil
    return withEffect(result, .refused, hint: failedStale ? staleHint : nil,
                      next: safe ? .getAppState(app: app, screenshot: actions.contains { ["click_at", "drag"].contains($0.str("type") ?? "") }) : nil)
}

// MARK: - Bounded subprocess

struct ShellResult { let status: Int32, output: String }
func shell(_ path: String, _ arguments: [String], timeout: Double = 15) -> ShellResult {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path); p.arguments = arguments
    p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return ShellResult(status: -1, output: "") }
    let timer = DispatchWorkItem {
        guard p.isRunning else { return }; p.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); timer.cancel()
    let out = String(decoding: data, as: UTF8.self)
    return p.terminationReason == .uncaughtSignal ? ShellResult(status: -1, output: out + "\nStopped after \(Int(timeout)) seconds.")
                                                  : ShellResult(status: p.terminationStatus, output: out)
}
