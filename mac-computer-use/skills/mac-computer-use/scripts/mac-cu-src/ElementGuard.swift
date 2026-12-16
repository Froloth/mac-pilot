import Foundation
import CoreGraphics

/// Value is intentionally absent. Editing text does not change the identity of its field.
struct ElementSnapshot: Equatable {
    let role: String
    let title: String?
    let description: String?
    let identifier: String?
    let frame: CGRect?
    let enabled: Bool
}

func checkElementFreshness(expected: ElementSnapshot, current: ElementSnapshot, frameTolerance: CGFloat = 1.0) -> String? {
    if expected.role != current.role { return "role changed" }
    if expected.title != current.title { return "title changed" }
    if expected.description != current.description { return "description changed" }
    if expected.identifier != current.identifier { return "identifier changed" }
    if expected.enabled && !current.enabled { return "became disabled" }
    switch (expected.frame, current.frame) {
    case let (a?, b?):
        if abs(a.origin.x - b.origin.x) > frameTolerance || abs(a.origin.y - b.origin.y) > frameTolerance {
            return "position changed"
        }
        if abs(a.size.width - b.size.width) > frameTolerance || abs(a.size.height - b.size.height) > frameTolerance {
            return "size changed"
        }
    case (nil, nil): break
    default: return "frame availability changed"
    }
    return nil
}

func isDialogContainer(role: String?, subrole: String?) -> Bool {
    let dialogs = ["AXSheet", "AXDialog", "AXSystemDialog"]
    return dialogs.contains(role ?? "") || (role == "AXWindow" && dialogs.contains(subrole ?? ""))
}

private let advisoryKeywords = [
    ("pay", ["pay", "purchase", "buy", "checkout", "order", "subscribe", "결제", "구매", "송금", "이체", "주문", "구독"]),
    ("delete", ["delete", "remove", "erase", "trash", "wipe", "destroy", "reset", "삭제", "지우기", "제거", "초기화", "휴지통"]),
    ("send", ["send", "post", "publish", "submit", "reply", "tweet", "전송", "보내기", "발송", "게시", "제출", "답장"]),
    ("credential", ["password", "passcode", "secret", "token", "api key", "apikey", "sign in", "signin", "log in", "login", "암호", "비밀번호", "패스코드", "로그인"])
]

/// Match English words (including camelCase identifiers) and Korean stems with particles.
private func advisoryWords(_ text: String) -> String {
    let split = text.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
    return " " + split.lowercased().split(whereSeparator: { !$0.isLetter }).joined(separator: " ") + " "
}

func isGenericConfirmation(role: String?, title: String?, description: String?, identifier: String?) -> Bool {
    guard role == "AXButton" else { return false }
    let confirms = ["ok", "confirm", "yes", "continue", "확인", "예", "계속"]
    return [title, description, identifier].compactMap { $0 }.contains {
        confirms.contains(advisoryWords($0).trimmingCharacters(in: .whitespaces))
    }
}

func normalizedKeyCombo(_ combo: String) -> String {
    combo.lowercased().components(separatedBy: "+").map {
        let part = $0.trimmingCharacters(in: .whitespaces)
        return part == "command" ? "cmd" : part
    }.joined(separator: "+")
}

func detectAdvisoryRisk(role: String?, title: String?, description: String?, identifier: String?,
                        inDialog: Bool, dialogText: String?, keyCombo: String?) -> String? {
    let visible = advisoryWords([title, description].compactMap { $0 }.joined(separator: " "))
    let labels = advisoryWords([title, description, identifier].compactMap { $0 }.joined(separator: " "))
    func matches(_ text: String, _ keywords: [String]) -> Bool {
        keywords.contains { text.contains($0.first?.isASCII == true ? " " + $0 + " " : $0) }
    }
    if matches(visible, ["don t", "do not", "dont", "not now", "안 함", "하지 않"]) { return nil }
    let cancelWords = ["cancel", "close", "dismiss", "back", "취소", "닫기", "아니요", "돌아가기"]
    let visibleCancel = matches(visible, cancelWords)
    let visibleRisk = advisoryKeywords.first(where: { matches(visible, $0.1) })?.0
    if visibleCancel {
        if let visibleRisk, visibleRisk == "delete" || visibleRisk == "pay" { return visibleRisk }
        return nil
    }
    if matches(labels, cancelWords) { return nil }
    switch normalizedKeyCombo(keyCombo ?? "") {
    case "cmd+delete", "cmd+backspace": return "delete"
    case "cmd+return", "cmd+enter": return "send"
    default: break
    }
    if let risk = advisoryKeywords.first(where: { matches(labels, $0.1) }) { return risk.0 }
    guard inDialog, let dialogText,
          isGenericConfirmation(role: role, title: title, description: description, identifier: identifier) else { return nil }
    let context = advisoryWords(dialogText)
    return advisoryKeywords.first { matches(context, $0.1) }?.0
}
