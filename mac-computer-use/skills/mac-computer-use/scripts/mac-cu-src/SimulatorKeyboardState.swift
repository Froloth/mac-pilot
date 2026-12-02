import Foundation

func simulatorPasteSelectionIsValid(_ s: NSRange, value: String) -> Bool {
    let len = value.utf16.count
    return s.location >= 0 && s.length >= 0 && s.location <= len && s.length <= len - s.location
}
func simulatorKeyboardInputMode(from preferences: [String: Any]) -> String {
    if let current = (preferences["KeyboardsCurrentAndNext"] as? [String])?.first, !current.isEmpty { return current }
    return preferences["KeyboardLastUsed"] as? String ?? ""
}
func keyboardInputMode(_ id: String) -> String {
    let res = shell("/usr/bin/xcrun", ["simctl", "spawn", id, "defaults", "export", "com.apple.keyboard.preferences", "-"])
    guard res.status == 0,
          let prefs = try? PropertyListSerialization.propertyList(from: Data(res.output.utf8), format: nil) as? [String: Any] else { return "" }
    return simulatorKeyboardInputMode(from: prefs)
}
