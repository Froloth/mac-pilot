import Foundation

@main
struct SimulatorMenuLauncherSelfcheck {
    static func pump(until condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        assert(condition(), "Timed out waiting for launcher state")
    }

    static func main() throws {
        let f = PreparationFixture.self

        // 1. Runtime grouping & disambiguation (same name, distinct build vs identical build)
        let dualDistinctBuild = """
        {
          "runtimes": [
            {"identifier": "\(f.runtime)", "name": "iOS 27.2", "platform": "iOS", "version": "27.2", "buildversion": "A1", "isAvailable": true},
            {"identifier": "\(f.duoRuntime)", "name": "iOS 27.2", "platform": "iOS", "version": "27.2", "buildversion": "D1", "isAvailable": true},
            {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-2", "name": "watchOS 27.2", "platform": "watchOS", "version": "27.2", "buildversion": "W1", "isAvailable": true}
          ],
          "devicetypes": [],
          "devices": {
            "\(f.runtime)": [
              {"udid": "\(f.id)", "name": "Phone", "state": "Shutdown", "isAvailable": true, "deviceTypeIdentifier": "\(f.phone)"},
              {"udid": "33333333-3333-4333-8333-333333333333", "name": "Unavailable", "state": "Shutdown", "isAvailable": false, "deviceTypeIdentifier": "\(f.phone)"}
            ],
            "\(f.duoRuntime)": [
              {"udid": "\(f.newID)", "name": "Duo", "state": "Booted", "isAvailable": true, "deviceTypeIdentifier": "\(f.duo)"}
            ],
            "com.apple.CoreSimulator.SimRuntime.watchOS-27-2": [
              {"udid": "44444444-4444-4444-8444-444444444444", "name": "Watch", "state": "Shutdown", "isAvailable": true, "deviceTypeIdentifier": "watch"}
            ]
          }
        }
        """
        let distinctInventory = try SimulatorPreparationInventory.decode(dualDistinctBuild, developerDirectory: "fixture")
        let distinctGroups = SimulatorMenuLauncher.groups(from: distinctInventory)
        assert(distinctGroups.count == 3)
        assert(distinctGroups.map(\.title).contains("iOS 27.2 (A1)"))
        assert(distinctGroups.map(\.title).contains("iOS 27.2 (D1)"))
        assert(distinctGroups.map(\.title).contains("watchOS 27.2"))
        assert(distinctGroups.flatMap(\.devices).allSatisfy(\.available), "Unavailable devices must be excluded")

        let dualSameBuild = dualDistinctBuild.replacingOccurrences(of: "\"buildversion\": \"D1\"", with: "\"buildversion\": \"A1\"")
        let sameBuildInventory = try SimulatorPreparationInventory.decode(dualSameBuild, developerDirectory: "fixture")
        let sameBuildGroups = SimulatorMenuLauncher.groups(from: sameBuildInventory)
        assert(sameBuildGroups.map(\.title).contains("iOS 27.2 · iOS-27-2"))
        assert(sameBuildGroups.map(\.title).contains("iOS 27.2 · iOS-27-2-iPhone19-4"))

        // 2. Titles and launchability
        let shutdown = distinctInventory.devices.first { $0.id == f.id }!
        let booted = distinctInventory.devices.first { $0.id == f.newID }!
        assert(SimulatorMenuLauncher.deviceMenuTitle(shutdown, openLCD: false, launching: false, claim: nil) == "Phone")
        assert(SimulatorMenuLauncher.deviceMenuTitle(booted, openLCD: false, launching: false, claim: nil) == "Duo · 실행 중")
        assert(SimulatorMenuLauncher.deviceMenuTitle(booted, openLCD: true, launching: false, claim: nil) == "Duo · LCD 열림")
        assert(SimulatorMenuLauncher.deviceMenuTitle(shutdown, openLCD: false, launching: true, claim: nil) == "Phone · 실행 중…")
        assert(SimulatorMenuLauncher.deviceMenuTitle(shutdown, openLCD: false, launching: false, claim: "Codex") == "Phone · 사용 중(Codex)")
        assert(SimulatorMenuLauncher.canLaunch(shutdown, openLCD: false, launching: false, claim: nil, busy: false))
        assert(!SimulatorMenuLauncher.canLaunch(shutdown, openLCD: false, launching: false, claim: "Codex", busy: false))
        assert(!SimulatorMenuLauncher.canLaunch(shutdown, openLCD: false, launching: false, claim: nil, busy: true))
        assert(SimulatorMenuLauncher.canLaunch(booted, openLCD: true, launching: false, claim: "Codex", busy: true), "Open LCD can always be focused")

        // 3. Refresh & launch Shutdown -> Booted + LCD open
        let fake = PreparationFake([f.json(state: "Shutdown"), f.json(state: "Shutdown"), f.json(state: "Booted")])
        var openedLCDs: [String] = []
        var focusedLCDs: [String] = []
        var notifications: [(String, String)] = []
        var boardRefreshes = 0
        var openSet: Set<String> = []
        let launcher = SimulatorMenuLauncher(
            backendFactory: { _ in fake.backend() },
            claims: { fake.owners },
            openLCD: { id, _ in
                openedLCDs.append(id)
                openSet.insert(id)
                return "opened"
            },
            isLCDOpen: { openSet.contains($0) },
            focusLCD: { focusedLCDs.append($0) },
            notify: { notifications.append(($0, $1)) },
            refreshBoards: { boardRefreshes += 1 }
        )
        launcher.refreshInventory(force: true)
        pump(until: { launcher.hasLoaded && !launcher.isRefreshing })
        assert(launcher.inventory.devices.count == 1 && launcher.lastRefreshError == nil)

        launcher.launch(deviceID: f.id, deviceName: "Phone")
        pump(until: { launcher.activeLaunch == nil && !openedLCDs.isEmpty })
        assert(openedLCDs == [f.id])
        assert(fake.commands.map { Array($0.dropFirst()) } == [["simctl", "boot", f.id], ["simctl", "bootstatus", f.id]])
        assert(boardRefreshes == 1)
        assert(launcher.inventory.devices.first(where: { $0.id == f.id })?.booted == true)
        assert(launcher.lastLaunchError == nil)

        // 4. Selecting an already-open LCD focuses it without rebooting
        launcher.launch(deviceID: f.id, deviceName: "Phone")
        assert(focusedLCDs == [f.id] && openedLCDs.count == 1)

        // 5. Claimed simulator is refused with notification and error message
        openSet.removeAll()
        fake.owners[f.id] = "Claude Code · Cards"
        launcher.launch(deviceID: f.id, deviceName: "Phone")
        assert(launcher.activeLaunch == nil)
        assert(launcher.lastLaunchError?.contains("Claude Code · Cards") == true)
        assert(notifications.count == 1)
        fake.owners.removeAll()

        // 6. Launch failure records error and notifies
        let failing = PreparationFake([f.json(state: "Shutdown")])
        failing.onCommand = { _ in throw SimulatorPreparationError("부팅 테스트 실패") }
        var failNotified = false
        let failLauncher = SimulatorMenuLauncher(
            backendFactory: { _ in failing.backend() },
            claims: { [:] },
            openLCD: { _, _ in "opened" },
            isLCDOpen: { _ in false },
            focusLCD: { _ in },
            notify: { _, body in failNotified = body.contains("부팅 테스트 실패") },
            refreshBoards: {}
        )
        failLauncher.launch(deviceID: f.id, deviceName: "Phone")
        pump(until: { failLauncher.activeLaunch == nil })
        assert(failLauncher.lastLaunchError?.contains("부팅 테스트 실패") == true && failNotified)

        // 7. Cancellation clears error without notifying
        let startedBoot = DispatchSemaphore(value: 0)
        var cancelNotified = false
        let cancelling = PreparationFake([f.json(state: "Shutdown"), f.json(state: "Booted")])
        var capturedTask: SimulatorPreparationTask?
        cancelling.onCommand = { _ in
            startedBoot.signal()
            for _ in 0..<100 {
                if capturedTask?.isCancelled == true {
                    throw SimulatorPreparationError("취소", kind: .cancelled)
                }
                usleep(10_000)
            }
            return ""
        }
        let cancelLauncher = SimulatorMenuLauncher(
            backendFactory: { task in capturedTask = task; return cancelling.backend() },
            claims: { [:] },
            openLCD: { _, _ in "opened" },
            isLCDOpen: { _ in false },
            focusLCD: { _ in },
            notify: { _, _ in cancelNotified = true },
            refreshBoards: {}
        )
        cancelLauncher.launch(deviceID: f.id, deviceName: "Phone")
        assert(startedBoot.wait(timeout: .now() + 3) == .success)
        cancelLauncher.cancelLaunch()
        pump(until: { cancelLauncher.activeLaunch == nil })
        assert(cancelLauncher.lastLaunchError == nil && !cancelNotified)

        print("PASS simulator menu launcher: runtime grouping, disambiguation, titles, launch/focus, claim guard, failure notification, cancellation")
    }
}
