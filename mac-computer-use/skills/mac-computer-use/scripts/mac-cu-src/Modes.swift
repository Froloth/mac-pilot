// User modes (`mac-cu --mode`, modes.json) and focus-overlay notifications.
import AppKit

let modesFile = savedAllowList.deletingLastPathComponent().appendingPathComponent("modes.json")
let modeChoices: [(name: String, values: [String])] = [
    ("input", ["auto", "background", "foreground"]),
    ("show", ["glow", "steps", "off"]),
]

func modes() -> [String: String] {
    let saved = (try? Data(contentsOf: modesFile)).flatMap(parseJSON) as? [String: String] ?? [:]
    return Dictionary(uniqueKeysWithValues: modeChoices.map { c in
        (c.name, saved[c.name].flatMap { c.values.contains($0) ? $0 : nil } ?? c.values[0])
    })
}

func runModeCommand(_ settings: [String]) -> Never {
    var current = modes()
    for s in settings {
        let p = s.split(separator: "=", maxSplits: 1).map(String.init)
        guard p.count == 2, let c = modeChoices.first(where: { $0.name == p[0] }), c.values.contains(p[1]) else {
            print("Unknown setting \(s). Use " + modeChoices.map { "\($0.name)=\($0.values.joined(separator: "|"))" }.joined(separator: " ") + ".")
            exit(2)
        }
        current[p[0]] = p[1]
    }
    if !settings.isEmpty, !saveModes(current) { print("Could not write \(modesFile.path)."); exit(1) }
    print(modeChoices.map { "\($0.name)=\(current[$0.name]!)" }.joined(separator: " "))
    exit(0)
}

func saveModes(_ modes: [String: String]) -> Bool {
    try? FileManager.default.createDirectory(at: modesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let data = try? JSONSerialization.data(withJSONObject: modes, options: [.sortedKeys]) else { return false }
    return (try? data.write(to: modesFile)) != nil
}

func tellOverlay(_ folder: String, pid: pid_t, _ record: [String: Any]) {
    let path = NSTemporaryDirectory() + folder
    try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    if let data = encodeJSON(record.merging(["time": Date().timeIntervalSince1970]) { $1 }) {
        FileManager.default.createFile(atPath: "\(path)/\(pid).json", contents: data)
    }
}
func showStep(_ step: String, goal: String?, pid: pid_t) { tellOverlay("mac-cu-status", pid: pid, ["goal": goal ?? "", "step": step]) }
func showGuides(_ boxes: [GuideBox], pid: pid_t) {
    tellOverlay("mac-cu-guides", pid: pid, ["boxes": boxes.map {
        ["n": $0.number, "x": $0.rect.minX, "y": $0.rect.minY, "w": $0.rect.width, "h": $0.rect.height]
    }])
}

func stepText(_ action: [String: Any], session: Session) -> String {
    var name = ""
    if let i = action.int("element"), session.elements.indices.contains(i) {
        let label = [kAXTitleAttribute, kAXDescriptionAttribute].lazy.compactMap { string(session.elements[i], $0) }.first { !$0.isEmpty }
        name = " · " + (label.map { String($0.prefix(30)) } ?? "요소 \(i)")
    }
    let len = action.str("text").map { " (\($0.count)자)" } ?? ""
    switch action.str("type") ?? "" {
    case "click": return (action.str("button") == "right" ? "오른쪽 클릭" : (action.int("count") ?? 1) > 1 ? "더블 클릭" : "클릭") + name
    case "set_value": return "값 넣기" + name + len
    case "type_text": return "입력" + len
    case "press_key": return "키 · " + (action.str("key") ?? "")
    case "select_text": return "텍스트 선택" + name
    case "scroll": return "스크롤 " + (action.str("direction") ?? "down") + name
    case "perform": return "동작 " + (action.str("action") ?? "") + name
    case "menu": return "메뉴 · " + (action["path"] as? [String] ?? []).joined(separator: " > ")
    case "click_at": return "클릭 (화면 위치)"
    case "drag": return "드래그"
    case "wait": return "기다림"
    case let other: return other
    }
}
