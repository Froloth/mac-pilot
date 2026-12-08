import Foundation

/// The facts about one running app that app lookup compares with the name the caller gives.
struct AppIdentity {
    var localizedName: String?
    var bundleIdentifier: String?
    var bundleName: String?
    var executableName: String?
    /// True for an app with a Dock icon (activation policy regular); false for accessory helpers.
    var regular: Bool

    func matches(_ wanted: String) -> Bool {
        [localizedName, bundleIdentifier, bundleName, executableName].contains { $0?.lowercased() == wanted }
    }
}

enum AppMatch: Equatable {
    case none
    case one(Int)
    case ambiguous([Int])
}

/// Chooses among running apps (regular and accessory only) for a lowercased name or bundle ID.
/// An exact bundle ID match wins. Otherwise, when several apps match, one regular app wins over
/// accessory helpers, such as Chrome's AlertNotificationService, which also shows the name "Google Chrome".
func matchApp(_ apps: [AppIdentity], wanted: String) -> AppMatch {
    let candidates = apps.indices.filter { apps[$0].matches(wanted) }
    let exact = candidates.filter { apps[$0].bundleIdentifier?.lowercased() == wanted }
    var chosen = exact.isEmpty ? candidates : exact
    if chosen.count > 1 {
        let regular = chosen.filter { apps[$0].regular }
        if regular.count == 1 { chosen = regular }
    }
    switch chosen.count {
    case 0: return .none
    case 1: return .one(chosen[0])
    default: return .ambiguous(chosen)
    }
}
