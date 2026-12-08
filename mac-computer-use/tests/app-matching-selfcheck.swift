import Foundation

// Checks app lookup by name or bundle ID (mac-cu-src/AppMatching.swift) with the processes Chrome runs.
@main struct AppMatchingSelfcheck {
    static func main() {
        let chrome = AppIdentity(localizedName: "Google Chrome", bundleIdentifier: "com.google.Chrome",
                                 bundleName: "Google Chrome", executableName: "Google Chrome", regular: true)
        let alerts = AppIdentity(localizedName: "Google Chrome", bundleIdentifier: "com.google.Chrome.framework.AlertNotificationService",
                                 bundleName: "Google Chrome Helper (Aperitif Alerts)", executableName: "Google Chrome Helper (Aperitif Alerts)", regular: false)
        let helper = AppIdentity(localizedName: "Google Chrome Helper (Aperitif)", bundleIdentifier: "com.google.Chrome.helper",
                                 bundleName: "Google Chrome Helper (Aperitif)", executableName: "Google Chrome Helper (Aperitif)", regular: false)
        let finder = AppIdentity(localizedName: "Finder", bundleIdentifier: "com.apple.finder", bundleName: "Finder", executableName: "Finder", regular: true)
        let helperOnlyA = AppIdentity(localizedName: "Tool", bundleIdentifier: "com.example.tool.a", bundleName: nil, executableName: nil, regular: false)
        let helperOnlyB = AppIdentity(localizedName: "Tool", bundleIdentifier: "com.example.tool.b", bundleName: nil, executableName: nil, regular: false)
        let regularA = AppIdentity(localizedName: "Twin", bundleIdentifier: "com.example.twin.a", bundleName: nil, executableName: nil, regular: true)
        let regularB = AppIdentity(localizedName: "Twin", bundleIdentifier: "com.example.twin.b", bundleName: nil, executableName: nil, regular: true)

        let running = [finder, alerts, helper, chrome]
        let cases: [(String, [AppIdentity], String, AppMatch)] = [
            ("name prefers the regular app over the alert helper", running, "google chrome", .one(3)),
            ("exact bundle ID", running, "com.google.chrome", .one(3)),
            ("exact helper bundle ID is honored", running, "com.google.chrome.framework.alertnotificationservice", .one(1)),
            ("only the helper runs", [finder, alerts], "google chrome", .one(1)),
            ("not running", [finder], "google chrome", .none),
            ("two accessory helpers stay ambiguous", [helperOnlyA, helperOnlyB], "tool", .ambiguous([0, 1])),
            ("two regular apps stay ambiguous", [regularA, regularB, helperOnlyA], "twin", .ambiguous([0, 1])),
            ("executable name", running, "finder", .one(0)),
        ]
        var failed = 0
        for (label, apps, wanted, expected) in cases {
            let got = matchApp(apps, wanted: wanted)
            if got != expected {
                failed += 1
                print("FAIL \(label): expected \(expected), got \(got)")
            }
        }
        print(failed == 0 ? "app matching: \(cases.count) cases passed" : "app matching: \(failed) of \(cases.count) cases failed")
        exit(failed == 0 ? 0 : 1)
    }
}
