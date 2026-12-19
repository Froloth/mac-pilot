import AppKit

private typealias Response = [String: Any]

private func exerciseDesktop() throws {
    let env = ProcessInfo.processInfo.environment
    let directory = URL(fileURLWithPath: env["MAC_CU_DESKTOP_CHECK"]!)
    let name = env["MAC_CU_DESKTOP_EXECUTABLE"]!
    let pid = try String(contentsOf: directory.appendingPathComponent("ready"), encoding: .utf8)
    guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess(),
          modesFile.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/"),
          modes()["input"] == "background", alwaysAllowed().contains("local.macpilot." + name.lowercased()) else {
        throw ToolError("Requires Accessibility, Screen Recording and isolated background settings.")
    }
    currentSession = AgentSession(fd: -1)
    let target = try session(for: name)
    guard target.pid == pid_t(pid), let prior = frontmostPID(), prior != target.pid else {
        throw ToolError("Expected the owned background fixture.")
    }
    func background() throws {
        let now = frontmostPID()
        let activated = FileManager.default.fileExists(atPath: directory.appendingPathComponent("activated").path)
        guard !activated, now != target.pid else {
            throw ToolError("Fixture became foreground during a background check (activated=\(activated), frontmost=\(now ?? -1), fixture=\(target.pid)).")
        }
    }
    func text(_ response: Response) -> String { response.dicts("content")?.first?.str("text") ?? "" }
    func tool(_ toolName: String, _ args: Response = [:], refusal: String? = nil) throws -> Response {
        guard let console = CGSessionCopyCurrentDictionary() as? [String: Any],
              console["CGSSessionScreenIsLocked"] as? Bool != true,
              console["kCGSSessionOnConsoleKey"] as? Bool == true, CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              !target.app.isTerminated, AXIsProcessTrusted() else { throw ToolError("Lost console or fixture.") }
        if toolName != "tutor" { try background() }
        let response = handleQueue.sync { callTool(toolName, args.merging(["app": name]) { _, app in app }) }
        if toolName != "tutor" { try background() }
        if let refusal {
            guard response.bool("isError") == true, response.dict("structuredContent")?.str("effect") == "refused",
                  text(response).contains(refusal) else { throw ToolError("Expected refusal for \(refusal). " + text(response)) }
        } else if response.bool("isError") == true { throw ToolError(text(response)) }
        return response
    }
    func control(_ identifier: String) throws -> (Int, AXUIElement) {
        try axNeed(target.elementByID.first { string($0.value, kAXIdentifierAttribute) == identifier },
                   "Missing " + identifier)
    }
    func value(_ identifier: String) throws -> String? {
        string(try control(identifier).1, kAXValueAttribute)
    }
    func actOn(_ actions: [Response], refusal: String? = nil) throws -> Response {
        try tool("act", ["foreground": false, "actions": actions], refusal: refusal)
    }

    let state = try tool("get_app_state")
    guard text(state).contains("search-field"), try value("search-field") == "initial" else { throw ToolError(text(state)) }
    print("PASS background get_app_state")
    let search = try control("search-field").0
    let write = try actOn([["type": "set_value", "element": search, "text": "sample"]])
    guard text(write).contains("set_value \(search) (verified)"), try value("search-field") == "sample" else {
        throw ToolError(text(write))
    }
    print("PASS background set_value readback")
    let submit = try actOn([["type": "click", "element": try control("submit-button").0]])
    let submitted = "Submitted: sample (#1)"
    guard try value("result-label") == submitted, submit.dict("structuredContent")?["advisoryRisk"] as? [String] == ["send"] else {
        throw ToolError("Missing submit result or send advisory. " + text(submit))
    }
    print("PASS background submit and advisory")
    // Start with a partial selection, so replacement requires select-all.
    let field = try control("search-field").0
    let selection = try actOn([["type": "select_text", "element": field, "text": "amp"]])
    guard text(selection).contains("select_text \(field) (verified)") else { throw ToolError(text(selection)) }
    let typing = try actOn([["type": "press_key", "key": "cmd+a"], ["type": "type_text", "text": "edited"]])
    guard try value("search-field") == "edited" else { throw ToolError("Replacement failed. " + text(typing)) }
    print("PASS background select_text, cmd+a and replacement")

    let (oldID, button) = try control("relabel-button")
    guard string(button, kAXTitleAttribute) == "Target A" else { throw ToolError("Unexpected initial label.") }
    try Data().write(to: directory.appendingPathComponent("relabel"))
    for _ in 0..<50 {
        if string(button, kAXTitleAttribute) == "Target B" { break }
        usleep(50_000)
    }
    guard string(button, kAXTitleAttribute) == "Target B" else { throw ToolError("Fixture did not relabel.") }
    _ = try actOn([["type": "click", "element": oldID]], refusal: "changed since get_app_state (title changed)")
    print("PASS stale element refusal")
    let blocked = try actOn([["type": "set_value", "element": try control("secure-field").0, "text": "test"]],
                  refusal: "cannot set values in secure text fields")
    guard let info = blocked.dict("structuredContent"), info["next_call"] == nil,
          info.dict("recovery")?.str("reason") == "authentication_required",
          info.dict("recovery")?.str("action") == "ask_user",
          text(blocked).hasPrefix("Ask the user") else { throw ToolError("Missing secure input guidance.") }
    print("PASS secure field refusal and user handoff")

    // Tutor brings the target forward. No further desktop input is allowed after this point.
    try background()
    guard try value("result-label") == submitted else { throw ToolError("Submit count changed before tutor.") }
    let original = frontmostPID().flatMap(NSRunningApplication.init(processIdentifier:))
    defer {
        TutorRuntime.shared.stopAll()
        if frontmostPID() == target.pid { original?.activate() }
    }
    let step: Response = ["title": "Find Submit", "target": ["identifier": "submit-button"]]
    let start = try tool("tutor", ["action": "start", "steps": [step]])
    usleep(500_000)
    let status = try tool("tutor", ["action": "status"])
    guard status.dict("structuredContent")?.str("resolution") == "focused", try value("result-label") == submitted else {
        throw ToolError("Tutor did not locate Submit without mutation. " + text(start) + text(status))
    }
    let stop = try tool("tutor", ["action": "stop"])
    guard stop.dict("structuredContent")?.str("status") == "cancelled", try value("result-label") == submitted else {
        throw ToolError("Tutor did not stop cleanly. " + text(stop))
    }
    print("PASS tutor focused Submit without submitting and stopped")
}

func checkDesktopE2E() -> Never {
    DispatchQueue.global().async {
        do { try exerciseDesktop(); exit(0) }
        catch { print("FAIL", error); exit(1) }
    }
    NSApplication.shared.run()
    exit(1)
}
