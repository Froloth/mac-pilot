import AppKit
import XPC

struct DeviceBackend {
    var list: () throws -> [PhysicalDeviceInfo], locked: (UUID) throws -> Bool
    var display: (PhysicalDeviceInfo) throws -> CGSize, screenshot: (UUID, CGSize) throws -> String
    var open: (UUID, CGSize) throws -> HIDLink, openFeatures: ((UUID, CGSize, Set<String>) throws -> HIDLink)? = nil
    var cancelled: () -> Bool = { false }, endSessions: (UUID?) -> Void = { _ in }
    var status: () -> String? = { nil }, xctestLocked: ((PhysicalDeviceInfo) throws -> Bool)?
}

private func checkDevice(_ ok: Bool, _ msg: String) throws { if !ok { throw ToolError(msg) } }

final class DeviceTool {
    static let maxTypeLength = 200
    private static let buttons: [String: UInt64] = ["home": 0x40, "lock": 0x30, "side": 0x30, "volumeUp": 0xE9, "volumeDown": 0xEA]
    static func transportName(_ t: String) -> String { t == "wired" ? "USB" : t == "localNetwork" ? "network" : t }
    private var selection: PhysicalDeviceInfo?
    private var allowed: UUID? { selection?.identifier }
    private let backend: DeviceBackend
    init(_ backend: DeviceBackend) { self.backend = backend }

    static func connectionProblem(_ d: PhysicalDeviceInfo) -> String? {
        if let p = d.pairingState, p != "paired" {
            return d.isAppleWatch
                ? "pair the companion iPhone in Xcode (Window > Devices and Simulators), then trust this Mac on the Apple Watch"
                : "the device is not paired with this Mac (\(p)). Connect it with a USB cable, unlock it and tap Trust, then retry"
        }
        if d.connectionState == "Connected" || d.tunnelState == "connected" { return nil }
        if let t = d.transport, t != "wired", d.pairingState == "paired" { return nil }
        return "\(d.connectionState ?? d.tunnelState ?? "unknown state"). Connect it with a USB cable, or keep it unlocked with Wi-Fi on the same network as this Mac (paired before over USB), then retry"
    }
    private func listed(_ id: UUID, rawID: String? = nil) throws -> PhysicalDeviceInfo {
        guard let d = try backend.list().first(where: { $0.identifier == id }) else { throw PhysicalDeviceError.noSuchDevice(rawID ?? id.uuidString) }
        return d
    }
    func checkFixtureAccess(_ id: UUID) throws {
        try checkDevice(allowed == id, "Allow this physical device first.")
        let target = try listed(id)
        if let p = Self.connectionProblem(target) { throw PhysicalDeviceError.unavailable(p) }
        let locked = try (target.isAppleWatch ? backend.xctestLocked.flatMap { try? $0(target) } : nil) ?? backend.locked(id)
        try checkDevice(!locked, "Unlock the selected device before staging a fixture.")
    }
    @discardableResult
    func checkXCTestAccess(_ id: UUID) throws -> PhysicalDeviceInfo {
        guard let selection, selection.identifier == id else { throw ToolError("Allow this physical device first.") }
        try checkDevice(selection.transport == "wired" || selection.pairingState == "paired", "Select a paired Apple Watch, or an iPhone or iPad over USB or paired on the network, for XCTest.")
        guard let readLock = backend.xctestLocked else { throw ToolError("The in-process XCTest lock check is unavailable.") }
        try checkDevice(try !readLock(selection), "Unlock the selected device before using XCTest.")
        return selection
    }

    func call(_ args: [String: Any]) throws -> [String: Any] {
        let action = args["action"] as? String ?? ""
        func text(_ v: String) -> [String: Any] { ["content": [["type": "text", "text": v]]] }
        if action == "list" {
            let devs = try backend.list()
            let body = devs.isEmpty ? "No physical devices found." : devs.map {
                "\($0.identifier.uuidString) | \($0.name) | \($0.connectionState ?? "unknown") | \($0.transport.map(Self.transportName) ?? "unknown transport") | \($0.osVersion ?? "unknown OS") | \($0.identifier == allowed ? "allowed" : "not allowed")"
            }.joined(separator: "\n")
            return text(body + (backend.status().map { "\n" + $0 } ?? ""))
        }
        try checkDevice(["allow", "release", "screenshot", "tap", "swipe", "key", "type", "button"].contains(action), "Unknown device action: \(action).")
        if action == "release" { selection = nil; backend.endSessions(nil); return text("Physical device permission released.") }
        guard let value = args["device"] as? String, let id = UUID(uuidString: value) else {
            throw ToolError("Use a physical device identifier (UUID), never its name. Run device list, then device allow with device set to that identifier.")
        }
        if action == "allow" {
            let found = try listed(id, rawID: value)
            if let p = Self.connectionProblem(found) { throw PhysicalDeviceError.unavailable(p) }
            if let prev = allowed, prev != id { backend.endSessions(prev) }
            selection = found
            return text("Allowed \(id.uuidString) (\(found.transport.map(Self.transportName) ?? "unknown transport")) for this server process.")
        }
        try checkDevice(allowed == id, "Device \(id.uuidString) is not allowed. Run device allow with device set to this identifier first.")
        let found = try listed(id, rawID: value)
        try checkDevice(!(found.isIPad && action != "screenshot"), "iPad uses XCTest (xctestStart…xctestStop) for UI automation, screenshot, and sensor_replay; raw HID input is unavailable.")
        if let p = Self.connectionProblem(found) { throw PhysicalDeviceError.unavailable(p) }
        try checkDevice(!(found.isAppleWatch && !["screenshot", "tap", "swipe"].contains(action)), "Apple Watch supports screenshot, tap and swipe, plus XCTest. Keyboard and iPhone buttons are unavailable.")
        let size = try backend.display(found)
        if action == "screenshot" {
            let cap = found.isIPad
                ? "iPad screen: \(Int(size.width))×\(Int(size.height)) points. Use XCTest actions (xctestDescribe, xctestTap, xctestType) for iPad input."
                : "Portrait screen: \(Int(size.width))×\(Int(size.height)) points; image pixels are input coordinates."
            return ["content": [["type": "text", "text": cap], ["type": "image", "data": try backend.screenshot(id, size), "mimeType": "image/jpeg"]]]
        }
        try checkDevice(try !backend.locked(id), "Device is locked or requires a passcode. Unlock it yourself and retry; mac-cu never enters a passcode.")
        func point(_ x: String, _ y: String) throws -> CGPoint {
            guard let px = (args[x] as? NSNumber)?.doubleValue, let py = (args[y] as? NSNumber)?.doubleValue,
                  px.isFinite, py.isFinite, px >= 0, py >= 0, px < size.width, py < size.height else {
                throw ToolError("\(x), \(y) must be coordinates inside the \(Int(size.width))×\(Int(size.height)) portrait screen in points.")
            }
            return CGPoint(x: px, y: py)
        }
        let seconds = (args["seconds"] as? NSNumber)?.doubleValue ?? (action == "swipe" ? 0.3 : 0.05)
        try checkDevice(seconds.isFinite && (0.02...10).contains(seconds), "seconds must be between 0.02 and 10.")
        var feature = PhysicalFeature.hid, deliver: (HIDLink, () -> HIDLink.Drain?) throws -> Void = { _, _ in }
        func sendChords(_ chords: [[UInt64]], on link: HIDLink, settle: () -> HIDLink.Drain?) throws {
            for (sent, chord) in chords.enumerated() {
                if backend.cancelled() {
                    let tail = settle() != nil ? "sent; the connection drained, which does not confirm the device acted." : "submitted to the device connection; delivery is not confirmed."
                    throw ToolError("Cancelled after \(sent) of \(chords.count) keys were " + tail)
                }
                link.chord(chord)
            }
        }
        switch action {
        case "tap":
            let p = try point("x", "y")
            deliver = { link, _ in link.touch(p, phase: 0, screen: nil); usleep(UInt32(seconds * 1_000_000)); link.touch(p, phase: 2, screen: nil) }
        case "swipe":
            let a = try point("x", "y"), b = try point("to_x", "to_y")
            deliver = { link, _ in
                link.touch(a, phase: 0, screen: nil)
                for s in 1...12 { usleep(UInt32(seconds / 12 * 1_000_000)); let t = CGFloat(s) / 12; link.touch(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), phase: 1, screen: nil) }
                link.touch(b, phase: 2, screen: nil)
            }
        case "key": let chord = try keyChord(args["key"] as? String ?? ""); deliver = { try sendChords([chord], on: $0, settle: $1) }
        case "type":
            guard let raw = args["text"] as? String, !raw.isEmpty else { throw ToolError("type needs text.") }
            try checkDevice(raw.count <= Self.maxTypeLength, "type accepts at most \(Self.maxTypeLength) characters per call; send longer text in parts.")
            let strokes: [(UInt64, Bool)]
            do { strokes = try keyStrokes(raw, korean: false) }
            catch { throw ToolError("type supports only US keyboard characters; select a US English hardware keyboard on the device. Unsupported text is refused.") }
            let chords = strokes.map { $0.1 ? [0xE1, $0.0] : [$0.0] }
            deliver = { try sendChords(chords, on: $0, settle: $1) }
        case "button":
            guard let u = Self.buttons[args["button"] as? String ?? ""] else { throw ToolError("button must be home, lock, side, volumeUp or volumeDown.") }
            feature = u == 0x40 ? PhysicalFeature.hid : PhysicalFeature.button
            deliver = { link, _ in
                try checkDevice(link.button(page: 0x0c, usage: u, down: true, feature: feature), "The device's button connection is not available; the button was not pressed. Check the connection and retry.")
                usleep(UInt32(seconds * 1_000_000)); link.button(page: 0x0c, usage: u, down: false, feature: feature)
            }
        default: throw ToolError("Unknown device action: \(action).")
        }
        let features: Set<String> = [feature], link = try backend.openFeatures?(id, size, features) ?? backend.open(id, size)
        func settle() -> HIDLink.Drain? {
            if let d = link.drain(features), d.acknowledged.isSuperset(of: features) { return d }
            _ = withExtendedLifetime(link) { usleep(500_000) }; return nil
        }
        try checkDevice(try !backend.locked(id), "Device became locked before the input was sent; nothing was sent. Unlock it yourself and retry; mac-cu never enters a passcode.")
        try deliver(link, settle)
        if let d = settle() {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { withExtendedLifetime(link) {} }
            return text("Sent \(action); the connection drained (barrier answered in \(Int((d.seconds * 1000).rounded())) ms). That does not confirm the device acted: check the device screen.")
        }
        return text("Submitted \(action) to the device connection; delivery is not confirmed. Check the device screen for the result.")
    }
}

private func devicectlResult(_ args: [String], timeout: Int = 15, failure: (String) -> PhysicalDeviceError) throws -> [String: Any] {
    let out = shell("/usr/bin/xcrun", ["devicectl"] + args + ["--json-output", "-", "--quiet", "--timeout", "\(timeout)"], timeout: Double(timeout + 3))
    guard out.status == 0, let i = out.output.firstIndex(of: "{"),
          let root = try? JSONSerialization.jsonObject(with: Data(out.output[i...].utf8)) as? [String: Any],
          let result = root["result"] as? [String: Any] else { throw failure(out.output) }
    return result
}
func physicalWithFallback<T>(_ sessions: PhysicalDeviceSessions, _ id: UUID, seconds: Double, _ what: String,
                             _ inProcess: @escaping (PhysicalDeviceSession) async throws -> T, fallback: () throws -> T) throws -> T {
    if let s = sessions.session(id), case .success(let v) = Result(catching: { try physicalBlocking(seconds, what) { try await inProcess(s) } }) { return v }
    return try fallback()
}

struct PhysicalInputRoute { let send: (xpc_object_t) -> Bool; let barrier: (Double) -> PhysicalHIDLink.Barrier }
func physicalInputLink(_ routes: [String: PhysicalInputRoute], connection: xpc_object_t, size: CGSize, deviceID: String, barrierWait: Double = 2) -> HIDLink {
    HIDLink(externalConnection: connection, size: size, deviceID: deviceID, send: { _, msg in
        routes[xpc_dictionary_get_string(msg, "featureIdentifier").map { String(cString: $0) } ?? ""]?.send(msg) ?? false
    }, drain: { features in
        var drained = HIDLink.Drain(); let start = CFAbsoluteTimeGetCurrent()
        for f in features.sorted() {
            guard let r = routes[f] else { drained.unconfirmed[f] = "no connection"; continue }
            switch r.barrier(barrierWait) {
            case .acknowledged: drained.acknowledged.insert(f)
            case .timedOut: drained.unconfirmed[f] = "no barrier answer within \(barrierWait) s"
            case .unsupported: drained.unconfirmed[f] = "barrier unavailable"
            case .failed(let reason): drained.unconfirmed[f] = reason
            }
        }
        drained.seconds = CFAbsoluteTimeGetCurrent() - start; return drained
    })
}

private func physicalBackend() -> DeviceBackend {
    let core = PhysicalDeviceLink(), sessions = PhysicalDeviceSessions(available: { core.inProcessCheck() }, makePort: { CoreDevicePort() })
    func info(_ cmd: String, _ id: UUID) throws -> [String: Any] {
        try devicectlResult(["device", "info", cmd, "--device", id.uuidString]) { .connectionRefused("devicectl \(cmd) failed; check Xcode, pairing and the device connection: \($0)") }
    }
    func openInput(_ id: UUID, _ size: CGSize, _ features: Set<String>) throws -> HIDLink {
        guard dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_remote_connection_send_message") != nil else { throw PhysicalDeviceError.symbolMissing("xpc_remote_connection_send_message") }
        var links: [String: PhysicalHIDLink] = [:]
        for f in [PhysicalFeature.hid] + features.subtracting([PhysicalFeature.hid]).sorted() {
            if let s = sessions.session(id) { _ = try? physicalBlocking(45, "the tunnel for input") { try await s.prepared(for: f) } }
            do { links[f] = try physicalBlocking(20, "HID connection") { try await core.openFeature(identifier: id, feature: f) } }
            catch PhysicalSessionError.timedOut { throw PhysicalDeviceError.connectionRefused("HID connection (\(f.split(separator: ".").last ?? "")) timed out; check pairing and try again") }
        }
        let routes = links.mapValues { r in PhysicalInputRoute(send: { r.send($0) }, barrier: { r.barrier(timeout: $0) }) }
        return physicalInputLink(routes, connection: links[PhysicalFeature.hid]!.connection, size: size, deviceID: id.uuidString)
    }
    return DeviceBackend(list: {
        let err = PhysicalDeviceError.unavailable("Cannot read the Xcode device inventory; install or select Xcode and retry.")
        guard let devs = try devicectlResult(["list", "devices"], failure: { _ in err })["devices"] as? [[String: Any]] else { throw err }
        let known = Dictionary((try? core.listDevices())?.map { ($0.identifier, $0) } ?? [], uniquingKeysWith: { a, _ in a })
        return devs.compactMap { item -> PhysicalDeviceInfo? in
            let props = item["properties"] as? [String: Any], hw = (props?["hardware"] as? [String: Any]) ?? (item["hardwareProperties"] as? [String: Any])
            guard let kind = hw?["deviceType"] as? String, ["iPhone", "iPad", "appleWatch"].contains(kind),
                  hw?["reality"] as? String == "physical", let raw = item["identifier"] as? String, let id = UUID(uuidString: raw) else { return nil }
            let conn = (props?["connection"] as? [String: Any]) ?? (item["connectionProperties"] as? [String: Any]), dev = item["deviceProperties"] as? [String: Any]
            let transport = conn?["transportType"] as? String, tunnel = conn?["tunnelState"] as? String; sessions.noteTransport(id, transport)
            let own = known[id], sys = ["appleWatch": "watchOS", "iPad": "iPadOS"][kind] ?? "iOS"
            return PhysicalDeviceInfo(identifier: id, name: own?.name ?? (dev?["name"] as? String ?? ""), model: hw?["marketingName"] as? String,
                osVersion: own?.osVersion ?? (dev?["osVersionNumber"] as? String).map { "\(sys) \($0)" }, transport: transport,
                connectionState: own?.connectionState ?? (tunnel == "connected" ? "Connected" : tunnel.map { "tunnel \($0)" }),
                pairingState: conn?["pairingState"] as? String, tunnelState: tunnel, hardwareUDID: hw?["udid"] as? String,
                isAppleWatch: kind == "appleWatch", isIPad: kind == "iPad")
        }
    }, locked: { id in
        try physicalWithFallback(sessions, id, seconds: 8, "the lock state", { try await $0.lockState() }, fallback: {
            guard let p = try info("lockState", id)["passcodeRequired"] as? Bool else { throw ToolError("Cannot read device lock state; input refused.") }
            return p
        })
    }, display: { dev in
        let disp = try physicalWithFallback(sessions, dev.identifier, seconds: 8, "the display", { try await $0.displayInfo() }, fallback: {
            let dInfo = try info("displays", dev.identifier)
            guard let d = (dInfo["displays"] as? [[String: Any]])?.first(where: { ($0["primary"] as? Bool) == true }),
                  let px = d["nativeSize"] as? [Double], px.count == 2, let sc = d["pointScale"] as? NSNumber else { return PhysicalDisplayState() }
            let ori = (dInfo["orientation"] as? [String: Any]).map { physicalUIOrientation($0["currentDeviceOrientation"] as? String ?? "unknown", nonFlat: $0["currentDeviceNonFlatOrientation"] as? String) }
            return .primary(pixels: CGSize(width: px[0], height: px[1]), scale: CGFloat(sc.doubleValue), rotation: d["currentOrientation"] as? String, orientation: ori)
        })
        guard let pts = disp.points(for: dev) else { throw ToolError("Cannot determine a primary portrait display; landscape and unknown orientation are refused.") }
        return pts
    }, screenshot: { id, size in
        let img = try physicalWithFallback(sessions, id, seconds: 10, "the screenshot", { s in
            for i in 0...5 { do { return try await s.capture() } catch PhysicalSessionError.busy where i < 5 { try await Task.sleep(nanoseconds: 60_000_000) } }
            throw PhysicalSessionError.busy
        }, fallback: {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("mac-cu-device-\(UUID().uuidString).png"); defer { try? FileManager.default.removeItem(at: url) }
            let res = shell("/usr/bin/xcrun", ["devicectl", "device", "capture", "screenshot", "--device", id.uuidString, "--destination", url.path, "--timeout", "15"], timeout: 18)
            guard res.status == 0, let cg = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw PhysicalDeviceError.connectionRefused("Screenshot failed; check pairing and connection: \(res.output)")
            }
            return cg
        })
        return try jpegBase64(img, size: size)
    }, open: { try openInput($0, $1, [PhysicalFeature.hid]) }, openFeatures: openInput,
       cancelled: { currentSession?.requestCancelled ?? false }, endSessions: { sessions.end($0) },
       status: { sessions.unavailableReason.map { "In-process CoreDevice is off (\($0)); screenshots and device state use devicectl (slower)." } },
       xctestLocked: { dev in
           guard let s = sessions.session(dev.identifier) else { throw ToolError("XCTest requires the in-process CoreDevice lock check.") }
           return try physicalBlocking(dev.isAppleWatch ? 45 : 8, "the XCTest lock state") { try await s.lockState() }
       })
}

let physicalDeviceTool = DeviceTool(physicalBackend())
func deviceTool(_ arguments: [String: Any]) throws -> [String: Any] { try physicalDeviceTool.call(arguments) }
