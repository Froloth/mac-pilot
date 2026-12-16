import Foundation
import CoreGraphics

@main
struct ElementGuardSelfcheck {
    static func main() {
        var checks = 0
        func expect(_ condition: Bool, _ label: String) {
            guard condition else { fatalError("FAIL " + label) }
            checks += 1
        }
        func snapshot(role: String = "AXTextField", title: String = "Search", description: String = "Query",
                      id: String = "search", x: CGFloat = 0, height: CGFloat = 24, enabled: Bool = true) -> ElementSnapshot {
            ElementSnapshot(role: role, title: title, description: description, identifier: id,
                            frame: CGRect(x: x, y: 1, width: 100, height: height), enabled: enabled)
        }
        func fresh(_ current: ElementSnapshot) -> Bool {
            checkElementFreshness(expected: snapshot(), current: current) == nil
        }
        expect(fresh(snapshot()), "identical")
        expect(fresh(snapshot(x: 0.5)), "small move")
        expect(fresh(snapshot(height: 25)), "inclusive tolerance")
        expect(!fresh(snapshot(x: 2)), "move")
        expect(!fresh(snapshot(height: 22)), "resize")
        expect(!fresh(snapshot(role: "AXButton")), "role")
        expect(!fresh(snapshot(title: "Find")), "title")
        expect(!fresh(snapshot(description: "Name")), "description")
        expect(!fresh(snapshot(id: "other")), "identifier")
        expect(!fresh(snapshot(enabled: false)), "disabled")
        expect(checkElementFreshness(expected: snapshot(enabled: false), current: snapshot(enabled: true)) == nil, "disabled to enabled allowed")
        expect(!Mirror(reflecting: snapshot()).children.contains { $0.label == "value" }, "editable value excluded")

        for role in ["AXSheet", "AXDialog", "AXSystemDialog"] {
            expect(isDialogContainer(role: role, subrole: nil), role)
            expect(isDialogContainer(role: "AXWindow", subrole: role), "window " + role)
        }
        expect(!isDialogContainer(role: "AXWindow", subrole: "AXStandardWindow"), "ordinary window")

        func risk(_ title: String, dialog: String? = nil, key: String? = nil, id: String? = nil) -> String? {
            detectAdvisoryRisk(role: "AXButton", title: title, description: nil, identifier: id,
                               inDialog: dialog != nil, dialogText: dialog, keyCombo: key)
        }
        for (label, titles) in [
            ("send", ["Send", "POST", "Publish", "Submit", "Reply", "Tweet", "전송", "보내기", "발송", "게시", "제출", "답장"]),
            ("delete", ["Delete", "Remove", "Erase", "Move to Trash", "Wipe", "Destroy", "Reset", "영구 삭제", "지우기", "제거", "초기화", "휴지통"]),
            ("pay", ["Pay now", "Purchase", "Buy", "Checkout", "Order", "Subscribe", "결제", "구매", "송금", "이체", "주문", "구독"]),
            ("credential", ["Password", "Passcode", "Secret", "Token", "API Key", "Sign In", "Log In", "암호", "비밀번호", "패스코드", "로그인"])
        ] {
            for title in titles { expect(risk(title) == label, title) }
        }
        for title in ["Cancel", "Close", "Dismiss", "Back", "취소", "닫기", "아니요", "돌아가기"] {
            expect(risk(title, dialog: "Delete file?", id: "delete-button") == nil, title)
        }
        for title in ["OK", "Confirm", "Yes", "Continue", "확인", "예", "계속"] {
            expect(risk(title, dialog: "파일을 삭제하시겠습니까?") == "delete", title)
        }
        expect(risk("OK", dialog: "Delete file?") == "delete", "English dialog")
        expect(risk("", id: "sendButton") == "send", "identifier")
        for key in ["cmd+delete", "command + Backspace"] { expect(risk("", key: key) == "delete", key) }
        for key in ["cmd+return", "Cmd+Enter"] { expect(risk("", key: key) == "send", key) }
        for title in ["OK", "Open", "Border", "Postpone", "Don't Send"] { expect(risk(title) == nil, title) }
        expect(risk("Delete and close") == "delete", "Delete and close stays delete")
        print("PASS element guard: \(checks) checks")
    }
}
