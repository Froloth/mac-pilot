import AppKit
import Foundation

// MARK: - GestureHub hand-off for Simulator and physical Apple device targets
//
// mac-cu never drives a Simulator or a real device itself (that work belongs to Froloth/GestureHub).
// When get_app_state, act or decide names such a target, mac-cu starts the GestureHub menu bar app in the
// background (if it is installed and not running) and refuses with a read-only GestureHub `next_call`.

enum GestureHubRoute: Equatable {
    /// Xcode Simulator: lease a simulator through GestureHub `device`.
    case simulator
    /// A real iPhone, iPad, Apple Watch… (iPhone Mirroring, a device name or identifier): GestureHub `physical`.
    case physical

    var nextCall: SafeNextCall { .gestureHub(tool: self == .simulator ? "device" : "physical", action: "list") }
}

let gestureHubBundleID = "dev.gesturehub.GestureHub"

private let simulatorTargets: Set<String> = ["simulator", "com.apple.iphonesimulator", "시뮬레이터"]
private let mirroringTargets: Set<String> = ["iphone mirroring", "iphone 미러링", "com.apple.screencontinuity"]
private let deviceWords = ["iphone", "ipad", "apple watch", "apple tv", "vision pro", "아이폰", "아이패드", "애플워치", "애플 워치"]

/// A CoreDevice/simulator UUID (8-4-4-4-12), a hardware UDID (8-16) or a legacy 40-hex UDID.
private func isDeviceIdentifier(_ key: String) -> Bool {
    let hex = CharacterSet(charactersIn: "0123456789abcdef")
    let parts = key.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
    guard parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(hex.contains) }) else { return false }
    return parts.map(\.count) == [8, 4, 4, 4, 12] || parts.map(\.count) == [8, 16] || parts.map(\.count) == [40]
}

/// Pure routing rule. `runningApp` is true when a running Mac app already matches the name, so a Mac app that merely
/// contains a device word ("iPhone Backup Utility") stays a desktop target. Simulator and iPhone Mirroring always route.
func gestureHubRoute(for target: String, runningApp: Bool) -> GestureHubRoute? {
    let key = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !key.isEmpty else { return nil }
    if simulatorTargets.contains(key) { return .simulator }
    if mirroringTargets.contains(key) || isDeviceIdentifier(key) { return .physical }
    if !runningApp, deviceWords.contains(where: key.contains) { return .physical }
    return nil
}

/// Whether a running regular or accessory app matches `target` (same lookup rule as get_app_state).
func runningAppMatches(_ target: String) -> Bool {
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
    let ids = apps.map { app in
        AppIdentity(localizedName: app.localizedName, bundleIdentifier: app.bundleIdentifier,
                    bundleName: app.bundleURL.flatMap { Bundle(url: $0) }?.object(forInfoDictionaryKey: "CFBundleName") as? String,
                    executableName: app.executableURL?.lastPathComponent, regular: app.activationPolicy == .regular)
    }
    if case .none = matchApp(ids, wanted: target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) { return false }
    return true
}

enum GestureHubLaunch: Equatable { case running, started, notInstalled, disabled }

/// Starts GestureHub's menu bar app in the background, like GestureHub's own launcher (`open -g -j -a … --args --menubar`).
/// MAC_CU_NO_GESTUREHUB_LAUNCH=1 (and CI) disable the launch for isolated checks.
func ensureGestureHubRunning(environment: [String: String] = ProcessInfo.processInfo.environment) -> GestureHubLaunch {
    if !NSRunningApplication.runningApplications(withBundleIdentifier: gestureHubBundleID).isEmpty { return .running }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: gestureHubBundleID) else { return .notInstalled }
    if environment["MAC_CU_NO_GESTUREHUB_LAUNCH"] == "1" || ["1", "true"].contains(environment["CI"]?.lowercased() ?? "") {
        return .disabled
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.addsToRecentItems = false
    config.arguments = ["--menubar"]
    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
        if let error { fputs("mac-cu: GestureHub launch failed: \(error.localizedDescription)\n", stderr) }
    }
    return .started
}

/// The refusal text for a routed target. GestureHub's MCP server (`gesturectl mcp`) is the agent's next step.
func gestureHubRefusal(target: String, route: GestureHubRoute, launch: GestureHubLaunch) -> String {
    let what = route == .simulator ? "Xcode Simulator" : "a physical Apple device"
    let state: String
    switch launch {
    case .running: state = "GestureHub is running."
    case .started: state = "mac-cu started GestureHub in the menu bar."
    case .disabled: state = "GestureHub is installed; automatic launch is disabled here."
    case .notInstalled:
        return "“\(target)” is \(what). mac-cu does not drive simulators or devices, and GestureHub is not installed. Install Froloth/GestureHub (https://github.com/Froloth/GestureHub) and use its MCP server."
    }
    let steps = route == .simulator
        ? "gesturehub device list → device acquire → gesture/input/inspect with the token → device release"
        : "gesturehub physical list → physical allow (device UUID) → screenshot/tap/swipe/xctest_* → physical release"
    return "“\(target)” is \(what). mac-cu does not drive simulators or devices; \(state) Use the GestureHub MCP server: \(steps)."
}

/// A refused tool result when `target` belongs to GestureHub (starting GestureHub as needed), else nil.
func gestureHubHandOff(target: String) -> [String: Any]? {
    guard let route = gestureHubRoute(for: target, runningApp: runningAppMatches(target)) else { return nil }
    let launch = ensureGestureHubRunning()
    var result = textResult(gestureHubRefusal(target: target, route: route, launch: launch), isError: true)
    result["structuredContent"] = ["gesturehub": ["route": route == .simulator ? "simulator" : "physical",
                                                  "launch": "\(launch)"]]
    return withEffect(result, .refused,
                      hint: launch == .notInstalled ? "Install GestureHub for simulator and device work." : "Continue with the GestureHub MCP server.",
                      next: launch == .notInstalled ? nil : route.nextCall)
}
