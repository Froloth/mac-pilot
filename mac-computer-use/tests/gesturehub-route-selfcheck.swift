import Foundation

// Checks the GestureHub hand-off rule (mac-cu-src/GestureHubRoute.swift): which targets route to GestureHub,
// the read-only next_call, the refusal text, and that the launch stays off under MAC_CU_NO_GESTUREHUB_LAUNCH.
@main struct GestureHubRouteSelfcheck {
    static func main() {
        var failed = 0
        func check(_ ok: Bool, _ label: String) { print("\(ok ? "PASS" : "FAIL") \(label)"); if !ok { failed += 1 } }

        let cases: [(String, Bool, GestureHubRoute?)] = [
            ("Simulator", true, .simulator),
            ("com.apple.iphonesimulator", true, .simulator),
            ("시뮬레이터", false, .simulator),
            ("iPhone Mirroring", true, .physical),
            ("com.apple.ScreenContinuity", true, .physical),
            ("6198787F-2780-55F0-B3C4-2756280A1A74", false, .physical),
            ("00008120-00165D900E60C01E", false, .physical),
            ("5e739ece95751406e5273ae44db62ae02acd8b7c", false, .physical),
            ("eyephone iPhone", false, .physical),
            ("아이패드", false, .physical),
            ("iPhone Backup Utility", true, nil),
            ("Finder", true, nil),
            ("com.apple.finder", true, nil),
            ("Xcode", true, nil),
            ("", false, nil),
            ("6198787F-2780-55F0-B3C4", false, nil),
        ]
        for (target, running, expected) in cases {
            let got = gestureHubRoute(for: target, runningApp: running)
            check(got == expected, "route \(target.isEmpty ? "<empty>" : target) running=\(running) -> \(String(describing: got))")
        }

        let sim = GestureHubRoute.simulator.nextCall.json, dev = GestureHubRoute.physical.nextCall.json
        check(sim["server"] as? String == "gesturehub" && sim["tool"] as? String == "device"
              && (sim["arguments"] as? [String: Any])?["action"] as? String == "list", "simulator next_call is gesturehub device list")
        check(dev["tool"] as? String == "physical" && (dev["arguments"] as? [String: Any])?["action"] as? String == "list",
              "physical next_call is gesturehub physical list")

        let refused = withEffect(textResult("x", isError: true), .refused, next: GestureHubRoute.physical.nextCall)
        let info = refused["structuredContent"] as? [String: Any]
        check(info?["effect"] as? String == "refused" && (info?["next_call"] as? [String: Any])?["tool"] as? String == "physical",
              "refusal carries effect and next_call")

        let started = gestureHubRefusal(target: "iPhone Mirroring", route: .physical, launch: .started)
        check(started.contains("started GestureHub") && started.contains("physical allow"), "started text names the physical flow")
        let missing = gestureHubRefusal(target: "Simulator", route: .simulator, launch: .notInstalled)
        check(missing.contains("not installed") && missing.contains("Froloth/GestureHub"), "missing text points to the GestureHub install")

        let launch = ensureGestureHubRunning(environment: ["MAC_CU_NO_GESTUREHUB_LAUNCH": "1"])
        check(launch != .started, "launch disabled by MAC_CU_NO_GESTUREHUB_LAUNCH (got \(launch))")

        if failed > 0 { print("gesturehub-route-selfcheck: \(failed) failed"); exit(1) }
        print("gesturehub-route-selfcheck: all passed")
    }
}
