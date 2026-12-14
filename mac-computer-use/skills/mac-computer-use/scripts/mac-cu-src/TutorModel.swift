// mac-tutor domain: step model, pure state machine, AX expectation evaluation and security invariants.
// Foundation/CoreGraphics only (no AppKit, no AX calls, no input synthesis) so it is checked headlessly.
import CoreGraphics
import Foundation

/// A rejected `tutor` argument. TutorRuntime reports it as a ToolError.
struct TutorInputError: Error, Equatable { let message: String; init(_ message: String) { self.message = message } }

enum TutorSessionStatus: String { case active, completed, cancelled }
enum TutorStepStatus: String { case pending, active, verified, completed, skipped }

enum TutorActionHint: String, CaseIterable {
    case click, toggle, type, select, menu, review
    /// Short Korean verb for the callout pill and target chip.
    var label: String {
        switch self {
        case .click: "클릭"
        case .toggle: "켜기/끄기"
        case .type: "직접 입력"
        case .select: "선택"
        case .menu: "메뉴"
        case .review: "확인"
        }
    }
}

/// Who caused a transition. Agent calls and the pane's buttons record different `lastEvent` values.
enum TutorActor: String { case user, agent, auto }

enum TutorEdge: String, CaseIterable { case top, bottom, left, right }

/// Status pairing for overlay and pane: every tone has an icon and a text label as well as a color.
enum TutorTone: String, CaseIterable {
    case active, verified, protected, warning
    var statusText: String {
        switch self {
        case .active: "● 진행 중"
        case .verified: "✓ 완료 감지됨"
        case .protected: "🛡 보호 화면 · 직접 조작"
        case .warning: "⚠ 창/요소 확인 필요"
        }
    }
}

private func normalizedKey(_ s: String) -> String { s.replacingOccurrences(of: "_", with: "").lowercased() }
private func nonEmpty(_ s: String?) -> String? {
    guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    return t
}
private func number(_ any: Any?) -> Double? {
    guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n.doubleValue
}
private func integer(_ any: Any?) -> Int? {
    guard let d = number(any), d.rounded() == d, abs(d) < 1e9 else { return nil }
    return Int(d)
}

// MARK: - Target and expectation specs

/// Window-relative fallback rectangle in points, origin at the window's top-left corner.
struct TutorRelativeRect: Equatable {
    var x: Double, y: Double, width: Double, height: Double
    init(x: Double, y: Double, width: Double, height: Double) { (self.x, self.y, self.width, self.height) = (x, y, width, height) }
    init(json: [String: Any]) throws {
        guard let x = number(json["x"]), let y = number(json["y"]), let w = number(json["width"]), let h = number(json["height"]),
              x.isFinite, y.isFinite, w > 0, h > 0, w < 20_000, h < 20_000 else {
            throw TutorInputError("target.rect needs finite {x, y, width, height} in points with positive width and height.")
        }
        self.init(x: x, y: y, width: w, height: h)
    }
    var json: [String: Any] { ["x": x, "y": y, "width": width, "height": height] }
    /// The rect in the same coordinate space as `window`, measured from its top-left (AX/screen-top coordinates).
    func absolute(inTopLeftWindow window: CGRect) -> CGRect { CGRect(x: window.minX + x, y: window.minY + y, width: width, height: height) }
}

struct TutorTargetSpec: Equatable {
    var element: Int?, identifier: String?, title: String?, role: String?, rect: TutorRelativeRect?
    var windowOnly = false

    init(element: Int? = nil, identifier: String? = nil, title: String? = nil, role: String? = nil,
         rect: TutorRelativeRect? = nil, windowOnly: Bool = false) {
        (self.element, self.identifier, self.title, self.role, self.rect, self.windowOnly) = (element, identifier, title, role, rect, windowOnly)
    }
    init(json: [String: Any]) throws {
        let known: Set<String> = ["element", "identifier", "title", "role", "rect", "windowonly"]
        if let extra = json.keys.first(where: { !known.contains(normalizedKey($0)) }) {
            throw TutorInputError("Unknown target field \"\(extra)\". Use element, identifier, title, role, rect or window_only.")
        }
        let value = { (k: String) in json.first { normalizedKey($0.key) == k }?.value }
        if let e = value("element") { guard let n = integer(e), n >= 0 else { throw TutorInputError("target.element must be a non-negative integer.") }; element = n }
        identifier = nonEmpty(value("identifier") as? String)
        title = nonEmpty(value("title") as? String)
        role = nonEmpty(value("role") as? String)
        if let r = value("rect") {
            guard let d = r as? [String: Any] else { throw TutorInputError("target.rect must be an object.") }
            rect = try TutorRelativeRect(json: d)
        }
        windowOnly = value("windowonly") as? Bool ?? false
    }
    /// No control to look for: the whole window is highlighted.
    var highlightsWindow: Bool { windowOnly || (element == nil && identifier == nil && title == nil && role == nil && rect == nil) }
    var json: [String: Any] {
        var o: [String: Any] = [:]
        if let element { o["element"] = element }; if let identifier { o["identifier"] = identifier }
        if let title { o["title"] = title }; if let role { o["role"] = role }; if let rect { o["rect"] = rect.json }
        if windowOnly { o["window_only"] = true }
        return o
    }
}

enum TutorExpectationKind: Equatable {
    case checked(Bool), valueEquals(String), elementAppears, elementDisappears, windowTitleContains(String), anyChange
    var name: String {
        switch self {
        case .checked: "checked"
        case .valueEquals: "value_equals"
        case .elementAppears: "element_appears"
        case .elementDisappears: "element_disappears"
        case .windowTitleContains: "window_title_contains"
        case .anyChange: "any_change"
        }
    }
}

struct TutorExpectation: Equatable {
    var kind: TutorExpectationKind
    /// Defaults to the step's own target.
    var target: TutorTargetSpec?

    init(kind: TutorExpectationKind, target: TutorTargetSpec? = nil) { self.kind = kind; self.target = target }
    init(json: [String: Any]) throws {
        let kindName = normalizedKey(json["kind"] as? String ?? "")
        let value = json["value"]
        switch kindName {
        case "checked":
            guard let b = (value ?? true) as? Bool else { throw TutorInputError("expect checked takes a boolean value (default true).") }
            kind = .checked(b)
        case "valueequals":
            guard let s = value as? String ?? (number(value).map { $0.rounded() == $0 ? String(Int($0)) : String($0) }) else {
                throw TutorInputError("expect value_equals needs a string value.")
            }
            kind = .valueEquals(s)
        case "elementappears": kind = .elementAppears
        case "elementdisappears": kind = .elementDisappears
        case "windowtitlecontains":
            guard let s = nonEmpty(value as? String) else { throw TutorInputError("expect window_title_contains needs a non-empty string value.") }
            kind = .windowTitleContains(s)
        case "anychange": kind = .anyChange
        default:
            throw TutorInputError("expect.kind must be checked, value_equals, element_appears, element_disappears, window_title_contains or any_change.")
        }
        if let t = json["target"] {
            guard let d = t as? [String: Any] else { throw TutorInputError("expect.target must be an object.") }
            target = try TutorTargetSpec(json: d)
        }
    }
    var json: [String: Any] {
        var o: [String: Any] = ["kind": kind.name]
        switch kind {
        case .checked(let b): o["value"] = b
        case .valueEquals(let s), .windowTitleContains(let s): o["value"] = s
        default: break
        }
        if let target { o["target"] = target.json }
        return o
    }
}

// MARK: - Resolution

enum TutorResolutionState: Equatable {
    case focused(frame: CGRect, clipped: Bool)
    case windowOnly(frame: CGRect)
    case offscreen(edge: TutorEdge, windowFrame: CGRect)
    case windowHidden
    case targetNotFound(windowFrame: CGRect)

    var name: String {
        switch self {
        case .focused: "focused"
        case .windowOnly: "window_only"
        case .offscreen: "offscreen"
        case .windowHidden: "window_hidden"
        case .targetNotFound: "target_not_found"
        }
    }
    /// The highlighted control or window is on screen.
    var isLocated: Bool { if case .focused = self { true } else if case .windowOnly = self { true } else { false } }
}

// MARK: - Steps and sessions

struct TutorStep: Equatable {
    var id: String
    var title: String
    var detail: String?
    var targetLabel: String?
    var target = TutorTargetSpec()
    var actionHint: TutorActionHint = .click
    var expect: TutorExpectation?
    var autoAdvance = false
    var status: TutorStepStatus = .pending

    static let fields: Set<String> = ["id", "title", "detail", "targetlabel", "target", "actionhint", "expect", "autoadvance"]

    init(id: String, title: String, detail: String? = nil, targetLabel: String? = nil, target: TutorTargetSpec = TutorTargetSpec(),
         actionHint: TutorActionHint = .click, expect: TutorExpectation? = nil, autoAdvance: Bool = false) {
        (self.id, self.title, self.detail, self.targetLabel, self.target) = (id, title, detail, targetLabel, target)
        (self.actionHint, self.expect, self.autoAdvance) = (actionHint, expect, autoAdvance)
    }
    init(json: [String: Any], index: Int) throws {
        self.init(id: "step-\(index + 1)", title: "")
        try apply(json, requireTitle: true, allowID: true)
    }

    /// Applies a full step object or a `step_patch`. Unknown fields are refused so typos never silently drop guidance.
    mutating func apply(_ json: [String: Any], requireTitle: Bool, allowID: Bool) throws {
        if let extra = json.keys.first(where: { !Self.fields.contains(normalizedKey($0)) || (!allowID && normalizedKey($0) == "id") }) {
            throw TutorInputError("Unknown step field \"\(extra)\".")
        }
        let value = { (k: String) in json.first { normalizedKey($0.key) == k }?.value }
        if allowID, let v = value("id") { guard let s = nonEmpty(v as? String) else { throw TutorInputError("step.id must be a non-empty string.") }; id = s }
        if let v = value("title") {
            guard let s = nonEmpty(v as? String) else { throw TutorInputError("step.title must be a non-empty string.") }
            title = String(s.prefix(240))
        } else if requireTitle { throw TutorInputError("Every step needs a title (one imperative line).") }
        if let v = value("detail") { detail = nonEmpty(v as? String).map { String($0.prefix(2000)) } }
        if let v = value("targetlabel") { targetLabel = nonEmpty(v as? String).map { String($0.prefix(80)) } }
        if let v = value("target") {
            guard let d = v as? [String: Any] else { throw TutorInputError("step.target must be an object.") }
            target = try TutorTargetSpec(json: d)
        }
        if let v = value("actionhint") {
            guard let s = v as? String, let hint = TutorActionHint(rawValue: s.lowercased()) else {
                throw TutorInputError("action_hint must be one of \(TutorActionHint.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            actionHint = hint
        }
        if let v = value("expect") {
            if v is NSNull { expect = nil } else {
                guard let d = v as? [String: Any] else { throw TutorInputError("step.expect must be an object.") }
                expect = try TutorExpectation(json: d)
            }
        }
        if let v = value("autoadvance") { guard let b = v as? Bool else { throw TutorInputError("auto_advance must be a boolean.") }; autoAdvance = b }
    }
}

struct TutorSessionState {
    var id: String
    var title: String
    var app: String
    var bundleID: String?
    var protectedSurface: Bool
    var status: TutorSessionStatus = .active
    var steps: [TutorStep]
    /// 0-based index of the current step.
    var current = 0
    var revision = 0
    var lastEvent = "started"
    var resolution: TutorResolutionState?
    /// The first observation of the current step; any_change and element_disappears compare with it.
    var baseline: TutorObservation?
    /// Revision at which the current step became verified with auto_advance; nil when no advance is pending.
    var autoAdvanceRevision: Int?
}

// MARK: - Observations and security invariants

/// What the runtime read for one expectation target. `value` is nil whenever the node is secure or in a credential sheet.
struct TutorObservation: Equatable {
    var windowFound = true
    var windowTitle: String?
    var targetFound = false
    var role: String?
    var subrole: String?
    var value: String?
    var checked: Bool?
    var redacted = false
    /// Non-secret state summary (title, sanitized value, flags, window-relative frame) for any_change.
    var fingerprint = ""
}

struct TutorSanitizedValue: Equatable { let value: String?; let redacted: Bool }

/// Hard rule: a secure text role or any node inside a credential sheet never yields its value, whatever was passed in.
func sanitizeTutorObservation(role: String?, subrole: String?, inCredentialSheet: Bool, rawValue: String?) -> TutorSanitizedValue {
    if isSecureTextRole(role: role, subrole: subrole) || inCredentialSheet { return TutorSanitizedValue(value: nil, redacted: true) }
    return TutorSanitizedValue(value: rawValue.map { String($0.prefix(512)) }, redacted: false)
}

/// Protected surfaces (System Settings, Keychain, Passwords, OS approval agents). `tutor` may highlight them but never acts.
func isProtectedTutorTarget(name: String, bundleID: String?) -> Bool { isProtectedTarget(name: name, bundleID: bundleID) }

enum TutorExpectationResult: Equatable {
    case satisfied, unsatisfied
    case refused(String)
}

func evaluateExpectation(_ expectation: TutorExpectation, baseline: TutorObservation?, current: TutorObservation) -> TutorExpectationResult {
    switch expectation.kind {
    case .checked(let want):
        guard current.targetFound else { return .unsatisfied }
        if current.redacted { return .refused("checked is not read inside a secure field or credential sheet.") }
        return current.checked == want ? .satisfied : .unsatisfied
    case .valueEquals(let want):
        if current.redacted || isSecureTextRole(role: current.role, subrole: current.subrole) {
            return .refused("value_equals is never evaluated on a secure text field or credential sheet; ask the user to confirm and use next.")
        }
        guard current.targetFound, let value = current.value else { return .unsatisfied }
        return value.trimmingCharacters(in: .whitespacesAndNewlines) == want.trimmingCharacters(in: .whitespacesAndNewlines) ? .satisfied : .unsatisfied
    case .elementAppears:
        return current.windowFound && current.targetFound ? .satisfied : .unsatisfied
    case .elementDisappears:
        guard current.windowFound || baseline?.windowFound == true else { return .unsatisfied }
        return !current.targetFound && baseline?.targetFound != false ? .satisfied : .unsatisfied
    case .windowTitleContains(let part):
        guard let title = current.windowTitle else { return .unsatisfied }
        return title.range(of: part, options: [.caseInsensitive, .diacriticInsensitive]) != nil ? .satisfied : .unsatisfied
    case .anyChange:
        guard let baseline else { return .unsatisfied }
        return baseline.fingerprint != current.fingerprint || baseline.targetFound != current.targetFound
            || baseline.windowTitle != current.windowTitle ? .satisfied : .unsatisfied
    }
}

// MARK: - State machine

struct TutorEngine {
    static let maxSteps = 20
    private(set) var state: TutorSessionState

    var currentStep: TutorStep { state.steps[state.current] }
    var isActive: Bool { state.status == .active }

    static func start(id: String = UUID().uuidString, title: String?, app: String, bundleID: String?, steps json: [[String: Any]]) throws -> TutorEngine {
        guard (1...maxSteps).contains(json.count) else { throw TutorInputError("start needs 1 to \(maxSteps) steps.") }
        var steps = try json.enumerated().map { try TutorStep(json: $0.element, index: $0.offset) }
        let ids = steps.map(\.id)
        guard Set(ids).count == ids.count else { throw TutorInputError("Step ids must be unique.") }
        steps[0].status = .active
        let state = TutorSessionState(id: id, title: nonEmpty(title) ?? "\(app) 안내", app: app, bundleID: bundleID,
                                      protectedSurface: isProtectedTutorTarget(name: app, bundleID: bundleID), steps: steps)
        return TutorEngine(state: state)
    }
    init(state: TutorSessionState) { self.state = state }

    private mutating func record(_ event: String) { state.revision += 1; state.lastEvent = event }
    private func requireActive() throws { guard isActive else { throw TutorInputError("The tutor session is \(state.status.rawValue).") } }
    private mutating func enter(_ index: Int) {
        state.current = index; state.steps[index].status = .active; state.baseline = nil; state.autoAdvanceRevision = nil
    }
    private mutating func leave(as status: TutorStepStatus) -> Bool {
        state.steps[state.current].status = status
        state.autoAdvanceRevision = nil; state.baseline = nil
        if state.current + 1 < state.steps.count { enter(state.current + 1); return false }
        state.status = .completed; return true
    }

    /// 다음/완료: the current step completes and the next becomes active, or the session completes.
    mutating func advance(by actor: TutorActor) throws {
        try requireActive(); _ = leave(as: .completed); record("\(actor.rawValue)_next")
    }
    /// 이전: the current step returns to pending and the previous one becomes active again.
    mutating func back(by actor: TutorActor) throws {
        try requireActive()
        guard state.current > 0 else { throw TutorInputError("Already at the first step.") }
        state.steps[state.current].status = .pending
        enter(state.current - 1); record("\(actor.rawValue)_prev")
    }
    mutating func skip(by actor: TutorActor) throws {
        try requireActive(); _ = leave(as: .skipped); record("\(actor.rawValue)_skip")
    }
    /// Jumps to a 1-based step. Steps passed over keep their status; steps after the target return to pending.
    mutating func goto(step oneBased: Int, by actor: TutorActor) throws {
        try requireActive()
        guard (1...state.steps.count).contains(oneBased) else { throw TutorInputError("step must be 1...\(state.steps.count).") }
        let index = oneBased - 1
        if state.steps[state.current].status == .active || state.steps[state.current].status == .verified, index != state.current {
            state.steps[state.current].status = index > state.current ? .skipped : .pending
        }
        for i in state.steps.indices where i > index && state.steps[i].status == .active { state.steps[i].status = .pending }
        enter(index); record("\(actor.rawValue)_goto")
    }
    /// Agent edits of a step (1-based, default current). A changed target or expectation re-arms verification.
    mutating func update(step oneBased: Int?, patch: [String: Any], title: String? = nil) throws {
        try requireActive()
        let index = (oneBased ?? state.current + 1) - 1
        guard state.steps.indices.contains(index) else { throw TutorInputError("step must be 1...\(state.steps.count).") }
        var step = state.steps[index]
        try step.apply(patch, requireTitle: false, allowID: false)
        if index == state.current, step.target != state.steps[index].target || step.expect != state.steps[index].expect {
            step.status = .active; state.baseline = nil; state.autoAdvanceRevision = nil
        }
        state.steps[index] = step
        if let title = nonEmpty(title) { state.title = title }
        record("agent_update")
    }
    mutating func markVerified() -> Bool {
        guard isActive, state.steps[state.current].status == .active else { return false }
        state.steps[state.current].status = .verified
        record("verified")
        if state.steps[state.current].autoAdvance { state.autoAdvanceRevision = state.revision }
        return true
    }
    /// The 900 ms confirmation beat elapsed. Advances only if nothing else happened since verification.
    mutating func fireAutoAdvance(expectedRevision: Int) -> Bool {
        guard isActive, state.autoAdvanceRevision == expectedRevision, state.revision == expectedRevision,
              state.steps[state.current].status == .verified else { return false }
        _ = leave(as: .completed); record("auto_next"); return true
    }
    mutating func cancel(event: String) -> Bool {
        guard isActive else { return false }
        state.status = .cancelled; state.autoAdvanceRevision = nil
        if state.steps[state.current].status == .active { state.steps[state.current].status = .pending }
        record(event); return true
    }
    /// Records the latest target resolution; only losing or regaining the target is a revisioned event.
    @discardableResult mutating func setResolution(_ resolution: TutorResolutionState) -> Bool {
        let was = state.resolution; state.resolution = resolution
        guard isActive, let was else { return false }
        if was.isLocated && !resolution.isLocated { record("target_lost"); return true }
        if !was.isLocated && resolution.isLocated { record("target_restored"); return true }
        return false
    }
    /// Feeds one observation of the current step's expectation. Returns true when the step became verified.
    mutating func evaluate(_ observation: TutorObservation) -> Bool {
        guard isActive, let expect = currentStep.expect else { return false }
        if state.baseline == nil { state.baseline = observation; if expect.kind == .anyChange { return false } }
        guard evaluateExpectation(expect, baseline: state.baseline, current: observation) == .satisfied else { return false }
        return markVerified()
    }

    // MARK: Presentation

    var tone: TutorTone {
        if isActive, let r = state.resolution, !r.isLocated { return .warning }
        if currentStep.status == .verified || state.status == .completed { return .verified }
        return state.protectedSurface ? .protected : .active
    }

    func snapshot(extra: [String: Any] = [:]) -> [String: Any] {
        var o: [String: Any] = [
            "sessionId": state.id, "status": state.status.rawValue, "revision": state.revision, "lastEvent": state.lastEvent,
            "title": state.title, "app": state.app, "protectedSurface": state.protectedSurface,
            "currentStep": state.current + 1, "totalSteps": state.steps.count, "tone": tone.rawValue,
            "steps": state.steps.enumerated().map { i, s in
                ["index": i + 1, "id": s.id, "title": s.title, "status": s.status.rawValue] as [String: Any]
            },
        ]
        if let bundleID = state.bundleID { o["bundleId"] = bundleID }
        if let r = state.resolution { o["resolution"] = r.name }
        if case .offscreen(let edge, _) = state.resolution { o["offscreenEdge"] = edge.rawValue }
        if let e = currentStep.expect { o["expect"] = e.kind.name }
        for (k, v) in extra { o[k] = v }
        return o
    }

    /// One or two lines for content[0].text; structuredContent carries the rest.
    var summary: String {
        let step = currentStep
        let head = "tutor \(state.status.rawValue) · \(state.app) · step \(state.current + 1)/\(state.steps.count) [\(step.status.rawValue)] · rev \(state.revision) · \(state.lastEvent)"
        let place = state.resolution.map { " · target \($0.name)" } ?? ""
        let shield = state.protectedSurface ? " · protected surface: the user acts, the agent only guides" : ""
        return head + place + shield + "\n" + step.title
    }
}

/// Everything the Tutor Pane shows, derived from engine state (pure, so the copy is checked headlessly).
struct TutorPaneContent: Equatable {
    struct Row: Equatable { let mark: String; let title: String; let current: Bool }
    var appName: String, windowName: String?, stepIndex: Int, totalSteps: Int
    var title: String, detail: String?, chipText: String
    var tone: TutorTone, statusText: String
    var rows: [Row]
    var canGoBack: Bool, isLastStep: Bool, verified: Bool, showRecover: Bool, finished: Bool

    init(engine: TutorEngine, windowName: String? = nil, appFrontmost: Bool = true) {
        let s = engine.state, step = engine.currentStep
        appName = s.app; self.windowName = windowName
        stepIndex = s.current + 1; totalSteps = s.steps.count
        title = s.status == .completed ? "모든 단계를 마쳤습니다" : s.status == .cancelled ? "안내를 닫았습니다" : step.title
        detail = s.status == .active ? step.detail : nil
        let label = step.targetLabel ?? step.target.title ?? step.target.identifier ?? (step.target.highlightsWindow ? "대상 창" : "대상 컨트롤")
        let hint = s.protectedSurface && step.actionHint == .type ? "직접 입력" : step.actionHint.label
        chipText = "◎ \(hint) · \(label)"
        tone = appFrontmost || !engine.isActive ? engine.tone : .warning
        statusText = s.status == .completed ? "✓ 모두 완료" : s.status == .cancelled ? "✕ 종료됨"
            : (!appFrontmost && engine.tone != .warning ? "⚠ 대상 앱이 뒤에 있음" : tone.statusText)
        rows = s.steps.enumerated().map { i, st in
            let mark = switch st.status {
            case .completed, .verified: "✓"
            case .active: "●"
            case .skipped: "↷"
            case .pending: "○"
            }
            return Row(mark: mark, title: "\(i + 1). \(st.title)", current: i == s.current)
        }
        canGoBack = engine.isActive && s.current > 0
        isLastStep = s.current == s.steps.count - 1
        verified = step.status == .verified
        showRecover = engine.isActive && tone == .warning
        finished = !engine.isActive
    }

    var stepPill: String { "\(stepIndex) / \(totalSteps)" }
    var primaryTitle: String { isLastStep ? "완료" : "다음" }
    /// The callout pill on the spotlight: `[N] <action> · <label>`.
    var callout: String { "[\(stepIndex)] " + chipText.dropFirst(2) }
}
