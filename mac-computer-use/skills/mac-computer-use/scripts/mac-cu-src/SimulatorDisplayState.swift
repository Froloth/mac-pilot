import Foundation

func simulatorCommandNeedsActiveScreen(_ action: String) -> Bool { action != "button" && action != "crown" }
func displays(of id: String, task: SimulatorPreparationTask? = nil) -> [[String: Any]]? {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("mac-cu-displays-\(id)-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let args = ["devicectl", "device", "info", "displays", "--device", id, "--quiet", "--json-output", file.path]
    let ok = task.map { (try? $0.run("/usr/bin/xcrun", args, timeout: 5, stream: false)) != nil } ?? (shell("/usr/bin/xcrun", args).status == 0)
    guard ok, let data = try? Data(contentsOf: file),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let raw = (json["result"] as? [String: Any])?["displays"] as? [[String: Any]] else { return nil }
    return raw.map(normalizeSimulatorDisplay)
}
func normalizeSimulatorDisplay(_ display: [String: Any]) -> [String: Any] {
    var r = display
    if r["active"] == nil, let state = r["backlightState"] as? String, state != "unknown" { r["active"] = state == "activeOn" }
    return r
}
struct SimulatorDisplayRefresh {
    private var version = 0, pending = false
    mutating func changed() { version += 1 }
    mutating func begin() -> Int? { guard !pending else { return nil }; pending = true; return version }
    mutating func finish(_ ticket: Int) -> Bool { pending = false; return ticket == version }
}
