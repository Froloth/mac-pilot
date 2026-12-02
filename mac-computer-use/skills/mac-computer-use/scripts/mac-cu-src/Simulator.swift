// Touches, keys, buttons and text for a booted iOS Simulator via CoreSimulator + dtuhidd XPC.
import AppKit
import IOKit
import XPC

let hidService = "com.apple.coredevice.feature.remote.hid.digitizer"
let vendorService = "com.apple.coredevice.feature.remote.hid.vendordefined"

final class HIDLink {
    struct Drain { var acknowledged: Set<String> = []; var unconfirmed: [String: String] = [:]; var seconds: Double = 0 }
    let deviceID: String, connection: xpc_connection_t, size: CGSize
    var warmed: Set<UInt64> = []
    private let transmit: (xpc_object_t) -> Bool, simulatorOverlay: Bool, statusLock = NSLock()
    private var isClosed = false, externalDrain: ((Set<String>) -> Drain)?
    var closed: Bool { get { statusLock.withLock { isClosed } } set { statusLock.withLock { isClosed = newValue } } }

    init(connection: xpc_connection_t, size: CGSize, deviceID: String, send: ((xpc_object_t) -> Bool)? = nil) {
        (self.connection, self.size, self.deviceID, self.simulatorOverlay) = (connection, size, deviceID, true)
        self.transmit = send ?? { msg in
            xpc_connection_send_message(connection, msg)
            let done = DispatchSemaphore(value: 0); xpc_connection_send_barrier(connection) { done.signal() }
            return done.wait(timeout: .now() + 2) == .success
        }
    }
    init(externalConnection connection: xpc_object_t, size: CGSize, deviceID: String,
         send: @escaping (xpc_object_t, xpc_object_t) -> Bool, drain: ((Set<String>) -> Drain)? = nil) {
        (self.connection, self.size, self.deviceID, self.simulatorOverlay) = (connection, size, deviceID, false)
        self.transmit = { send(connection, $0) }; self.externalDrain = drain
    }
    static func xpc(_ entries: [String: Any] = [:]) -> xpc_object_t {
        let d = xpc_dictionary_create(nil, nil, 0)
        for (k, v) in entries {
            switch v {
            case let s as String: xpc_dictionary_set_string(d, k, s)
            case let b as Bool: xpc_dictionary_set_bool(d, k, b)
            case let u as UInt64: xpc_dictionary_set_uint64(d, k, u)
            case let i as Int64: xpc_dictionary_set_int64(d, k, i)
            case let f as Double: xpc_dictionary_set_double(d, k, f)
            case let data as Data: data.withUnsafeBytes { xpc_dictionary_set_data(d, k, $0.baseAddress!, data.count) }
            case let sub as [String: Any]: xpc_dictionary_set_value(d, k, xpc(sub))
            case let obj as xpc_object_t: xpc_dictionary_set_value(d, k, obj)
            default: break
            }
        }
        return d
    }
    func drain(_ features: Set<String>) -> Drain? { externalDrain?(features) }
    @discardableResult func send(_ type: String, _ payload: xpc_object_t, feature: String = hidService) -> Bool {
        !closed && transmit(Self.xpc(["messageType": type, "isBarrier": false, "featureIdentifier": feature, "payload": payload])) && !closed
    }
    func key(_ usage: UInt64, down: Bool) {
        send("IndigoKeyboardButtonEvent", Self.xpc(["usageCode": usage, "state": UInt64(down ? 1 : 2)])); usleep(15_000)
    }
    @discardableResult func button(page: UInt64, usage: UInt64, down: Bool, feature: String = hidService) -> Bool {
        send("IndigoButtonEvent", Self.xpc(["usagePage": page, "usageCode": usage, "state": UInt64(down ? 1 : 2)]), feature: feature)
    }
    func touch(_ point: CGPoint, phase: UInt64, screen: ActiveScreen?, second: CGPoint? = nil) {
        func pos(_ p: CGPoint) -> [String: Any] {
            let at = screen?.normalized(p) ?? CGPoint(x: p.x / size.width, y: p.y / size.height)
            return ["x": Double(at.x), "y": Double(at.y)]
        }
        let target = screen?.target ?? 0
        func event(_ phase: UInt64) {
            var f: [String: Any] = ["pointOne": pos(point), "eventType": phase, "edge": UInt64(0), "target": target]
            if let second { f["pointTwo"] = pos(second) }
            send("IndigoDigitizerEvent", Self.xpc(f))
        }
        if simulatorOverlay, target != 0, !warmed.contains(target) { event(2); usleep(400_000); warmed.insert(target) }
        event(phase)
        guard simulatorOverlay else { return }
        let contacts = [GestureContact(id: 1, point: point, touching: phase != 2)] + (second.map { [GestureContact(id: 2, point: $0, touching: phase != 2)] } ?? [])
        showSimulatorTouches(deviceID, contacts: contacts, screen: screen)
    }
    func deviceControl(_ source: String, _ type: String, _ value: Any) throws {
        let report: [String: Any] = ["provider": "com.apple.Virtualization.VirtualMachines", "source": source, "type": type, "value": value]
        let payload = Self.xpc(["usagePage": UInt64(0xff61), "usage": UInt64(0x5b), "version": UInt64(0),
                                "data": IOCFSerialize(report as CFDictionary, 1) as Data])
        guard send("IndigoVendorDefinedEvent", payload, feature: vendorService) else {
            throw ToolError("The device control could not be delivered. Read the device state before retrying.")
        }
    }
    func crown(_ amount: Double) {
        let steps = max(Int((abs(amount) / 6).rounded(.up)), 1), step = amount / Double(steps)
        crownEvent(1, step / 2); for _ in 0..<steps { crownEvent(4, step) }; crownEvent(8, 0)
    }
    func crownEvent(_ phase: UInt64, _ dy: Double) {
        send("IndigoScrollEvent", Self.xpc(["point": ["x": 0.0, "y": dy, "z": 0.0], "phase": phase, "momentum": UInt64(0), "target": UInt64(0)]),
             feature: "com.apple.coredevice.feature.remote.hid.scroll")
        usleep(20_000)
    }
    func chord(_ usages: [UInt64]) { usages.forEach { key($0, down: true) }; usages.reversed().forEach { key($0, down: false) } }
}

var hidLinks: [String: HIDLink] = [:], simulatorRotationStates: [String: SimulatorRotationState] = [:]

// MARK: - CoreSimulator
func simulatorDevices() throws -> [NSObject] {
    guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
          let ctxClass = NSClassFromString("SimServiceContext") as AnyObject? else {
        throw ToolError("CoreSimulator was not found. Install Xcode and its iOS Simulator.")
    }
    let devDir = shell("/usr/bin/xcode-select", ["-p"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
    typealias CtxFn = @convention(c) (AnyObject, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> AnyObject?
    typealias SetFn = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>?) -> AnyObject?
    var error: NSError?
    let ctxSel = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:"), setSel = NSSelectorFromString("defaultDeviceSetWithError:")
    guard let ctxIMP = class_getMethodImplementation(object_getClass(ctxClass), ctxSel),
          let ctx = unsafeBitCast(ctxIMP, to: CtxFn.self)(ctxClass, ctxSel, devDir as NSString, &error),
          let setIMP = class_getMethodImplementation(object_getClass(ctx), setSel),
          let set = unsafeBitCast(setIMP, to: SetFn.self)(ctx, setSel, &error),
          let devices = set.value(forKey: "devices") as? [NSObject] else {
        throw ToolError("CoreSimulator did not give the simulators: \(error?.localizedDescription ?? "no reason").")
    }
    return devices
}
func udid(of device: NSObject) -> String { (device.value(forKey: "UDID") as? NSUUID)?.uuidString ?? "" }
func isBooted(_ device: NSObject) -> Bool { device.value(forKey: "stateString") as? String == "Booted" }
func screenSize(of device: NSObject) -> CGSize {
    let type = device.value(forKey: "deviceType") as? NSObject
    let px = (type?.value(forKey: "mainScreenSize") as? NSValue)?.sizeValue ?? .zero
    let scale = CGFloat((type?.value(forKey: "mainScreenScale") as? NSNumber)?.doubleValue ?? 1)
    return CGSize(width: px.width / scale, height: px.height / scale)
}
func bootedDevice(_ name: String) throws -> NSObject {
    let booted = try simulatorDevices().filter(isBooted)
    let names = booted.map { "\($0.value(forKey: "name") ?? "?") (\(udid(of: $0)))" }.joined(separator: ", ")
    let matches = name.isEmpty ? booted : booted.filter { udid(of: $0).caseInsensitiveCompare(name) == .orderedSame || $0.value(forKey: "name") as? String == name }
    if matches.count == 1 { return matches[0] }
    if name.isEmpty { throw ToolError(booted.isEmpty ? "No simulator is booted." : "Several simulators are booted. Name one in device: \(names).") }
    throw ToolError(matches.isEmpty ? "No booted simulator \"\(name)\". Booted: \(names.isEmpty ? "none" : names)."
                                    : "Several booted simulators are named \"\(name)\". Use the UDID: \(names).")
}
func simulatorConnection(_ device: NSObject, _ service: String) throws -> xpc_connection_t {
    typealias LookupFn = @convention(c) (AnyObject, Selector, NSString, UnsafeMutablePointer<NSError?>?) -> UInt32
    let sel = NSSelectorFromString("lookup:error:"); var error: NSError?
    guard let imp = class_getMethodImplementation(object_getClass(device), sel) else { throw ToolError("This CoreSimulator has no lookup:error:.") }
    let port = unsafeBitCast(imp, to: LookupFn.self)(device, sel, service as NSString, &error)
    guard port != 0 else {
        throw ToolError("The simulator has no \(service) (it needs Xcode 27 or later, and a fully booted simulator): \(error?.localizedDescription ?? "no reason").")
    }
    let h = dlopen(nil, RTLD_NOW)
    guard let epSym = dlsym(h, "xpc_endpoint_create_mach_port_4sim"), let connSym = dlsym(h, "xpc_connection_create_from_endpoint"),
          let sim2Host = dlsym(h, "xpc_connection_enable_sim2host_4sim"),
          let ep = unsafeBitCast(epSym, to: (@convention(c) (mach_port_t, UInt64, UInt64) -> xpc_object_t?).self)(port, 0, 0),
          let conn = unsafeBitCast(connSym, to: (@convention(c) (xpc_object_t) -> xpc_connection_t?).self)(ep) else {
        throw ToolError("macOS has no XPC connection to simulator ports.")
    }
    unsafeBitCast(sim2Host, to: (@convention(c) (xpc_connection_t) -> Void).self)(conn)
    return conn
}
func simulatorHIDConnectionFailed(_ link: HIDLink, deviceID id: String) {
    link.closed = true
    handleQueue.async { guard hidLinks[id] === link else { return }; invalidateSimulatorObservation(id); showSimulatorTouches(id, contacts: [], screen: nil) }
}
func hidLink(for device: NSObject) throws -> HIDLink {
    let id = udid(of: device)
    if let link = hidLinks[id], !link.closed { return link }
    invalidateSimulatorObservation(id)
    let conn = try simulatorConnection(device, hidService), link = HIDLink(connection: conn, size: screenSize(of: device), deviceID: id)
    xpc_connection_set_event_handler(conn) { if xpc_get_type($0) == XPC_TYPE_ERROR { simulatorHIDConnectionFailed(link, deviceID: id) } }
    xpc_connection_resume(conn); hidLinks[id] = link; link.key(0xE1, down: false); usleep(1_000_000)
    return link
}

// MARK: - Screens
struct ActiveScreen {
    let id: String, name: String, target: UInt64, unrotated: CGSize
    var rotation: String, foldable = true, primary = false, framebufferRotation: String? = nil
    var guestRotation: String { framebufferRotation ?? rotation }
    var presentationQuarterTurns: Int { (rotationQuarterTurns(rotation) - rotationQuarterTurns(guestRotation) + 4) % 4 }
    var guestPoints: CGSize { guestRotation == "rot90" || guestRotation == "rot270" ? CGSize(width: unrotated.height, height: unrotated.width) : unrotated }
    var points: CGSize { rotation == "rot90" || rotation == "rot270" ? CGSize(width: unrotated.height, height: unrotated.width) : unrotated }
    func presentingGuestFrame(_ frame: CGRect) -> CGRect {
        ActiveScreen(id: id, name: name, target: target, unrotated: guestPoints, rotation: "rot\(presentationQuarterTurns * 90)").shown(frame)
    }
    func normalized(_ p: CGPoint) -> CGPoint {
        let (w, h) = (unrotated.width, unrotated.height)
        let u = rotation == "rot90" ? CGPoint(x: p.y, y: h - p.x) : rotation == "rot180" ? CGPoint(x: w - p.x, y: h - p.y)
              : rotation == "rot270" ? CGPoint(x: w - p.y, y: p.x) : p
        return CGPoint(x: u.x / w, y: u.y / h)
    }
    func shown(_ r: CGRect) -> CGRect {
        let (w, h) = (unrotated.width, unrotated.height)
        return rotation == "rot90" ? CGRect(x: h - r.maxY, y: r.minX, width: r.height, height: r.width)
             : rotation == "rot180" ? CGRect(x: w - r.maxX, y: h - r.maxY, width: r.width, height: r.height)
             : rotation == "rot270" ? CGRect(x: r.minY, y: w - r.maxX, width: r.height, height: r.width) : r
    }
}
func integratedSimulatorDisplays(_ displays: [[String: Any]]) -> [[String: Any]] {
    displays.filter { ($0["type"] as? [String: Any])?["integrated"] != nil }
}
var touchscreenTargets: [String: [String: UInt64]] = [:]
func activeScreen(of device: NSObject, readback: [[String: Any]]? = nil) throws -> ActiveScreen? {
    let id = udid(of: device); simulatorObserver(id).invalidate()
    guard let raw = readback ?? displays(of: id) else { return nil }
    if touchscreenTargets[id] == nil, integratedSimulatorDisplays(raw).count > 1 { touchscreenTargets[id] = try touchscreens(of: device) }
    var state = simulatorRotationStates[id] ?? SimulatorRotationState()
    state.observe(SimulatorRotationObservation.read(raw)); simulatorRotationStates[id] = state
    return try simulatorScreen(raw, targets: touchscreenTargets[id] ?? [:], pose: state.presentation)
}
func simulatorScreen(_ displays: [[String: Any]], targets: [String: UInt64], pose: SimulatorOrientation?) throws -> ActiveScreen? {
    let integrated = integratedSimulatorDisplays(displays)
    guard !integrated.isEmpty else { return nil }
    guard let on = routedSimulatorDisplay(integrated) else {
        throw ToolError(integrated.contains(where: { $0["active"] == nil })
            ? "CoreDevice could not identify the active simulator screen."
            : "No screen of the simulator is on. Press the lock button to wake it, then try again.")
    }
    guard let bounds = on["bounds"] as? [[NSNumber]], bounds.count == 2, bounds[1].count == 2,
          bounds[1].allSatisfy({ $0.doubleValue > 0 }), let scale = on.dbl("pointScale"), scale > 0 else {
        throw ToolError("CoreDevice did not return valid simulator screen dimensions.")
    }
    let foldable = integrated.count > 1, rotation = on.str("currentOrientation") ?? "rot0"
    if !foldable && rotation == "rot0" && pose == nil { return nil }
    guard let target = foldable ? on.str("uniqueId").flatMap({ targets[$0] }) : 0 else {
        throw ToolError("The active screen has no known touchscreen. Refresh the device connection.")
    }
    var screen = ActiveScreen(id: "\(on["displayId"] ?? "")", name: on.str("name") ?? "main", target: target,
        unrotated: CGSize(width: bounds[1][0].doubleValue / scale, height: bounds[1][1].doubleValue / scale),
        rotation: rotation, foldable: foldable, primary: on.bool("primary") ?? false)
    if let pose { screen.framebufferRotation = rotation; screen.rotation = pose.screenRotation(inner: foldable && !screen.primary) }
    return screen
}
struct SimulatorObservedScreen { let booted: Bool, screen: ActiveScreen?, angle: Double?; var rotationObservation: SimulatorRotationObservation? = nil }
private let simulatorObservationLock = NSLock()
private var simulatorObservationLanes: [String: SimulatorObservationLane<SimulatorObservedScreen>] = [:]
private var simulatorAngleLanes: [String: SimulatorObservationLane<Double>] = [:]
private func observationLane<T>(_ map: inout [String: SimulatorObservationLane<T>], _ id: String) -> SimulatorObservationLane<T> {
    simulatorObservationLock.withLock {
        if let lane = map[id] { return lane }; let lane = SimulatorObservationLane<T>(); map[id] = lane; return lane
    }
}
func simulatorObserver(_ id: String) -> SimulatorObservationLane<SimulatorObservedScreen> { observationLane(&simulatorObservationLanes, id) }
func simulatorAngleObserver(_ id: String) -> SimulatorObservationLane<Double> { observationLane(&simulatorAngleLanes, id) }
func invalidateSimulatorObservation(_ id: String) { simulatorObserver(id).invalidate(); simulatorAngleObserver(id).invalidate() }
func observeSimulator(_ device: NSObject, for seconds: TimeInterval = 0) {
    let id = udid(of: device), lane = simulatorObserver(id), ticket = lane.ticket
    let targets = touchscreenTargets[id] ?? [:], pose = simulatorRotationStates[id]?.presentation, window = DispatchQueue.main.sync { simulatorWindows[id] }
    lane.observe(for: seconds, read: { task in
        guard isBooted(device) else { return SimulatorObservedScreen(booted: false, screen: nil, angle: nil) }
        guard let raw = displays(of: id, task: task), !task.isCancelled,
              case let .success(proj) = Result(catching: { try simulatorScreen(raw, targets: targets, pose: pose) }) else { return nil }
        return SimulatorObservedScreen(booted: true, screen: proj, angle: nil, rotationObservation: SimulatorRotationObservation.read(raw))
    }, receive: { [weak window] val in
        guard let window, simulatorWindows[id] === window else { return }
        guard val.booted else { window.window.close(); return }
        window.show(val.screen); window.observedRotation(val.rotationObservation)
        handleQueue.async {
            guard lane.isCurrent(ticket) else { return }
            var s = simulatorRotationStates[id] ?? SimulatorRotationState(); s.observe(val.rotationObservation); simulatorRotationStates[id] = s
        }
        if !window.toolbox.busy && !window.toolbox.manualPending { window.pointerGeometryReady = true }
    })
    if !targets.isEmpty {
        simulatorAngleObserver(id).observe(for: seconds, read: { task in
            guard isBooted(device), !task.isCancelled else { return nil }
            return try? hingeAngle(of: device, cancelled: { task.isCancelled })
        }, receive: { [weak window] angle in
            guard let window, simulatorWindows[id] === window else { return }
            window.toolbox.updateAngle(angle); window.content.chrome.updateAngle(angle)
        })
    }
}
func hingeAngle(of device: NSObject, cancelled: () -> Bool = { false }) throws -> Double {
    let feature = "com.apple.coredevice.feature.monitormotion", conn = try simulatorConnection(device, feature)
    let sample = DispatchSemaphore(value: 0), valueLock = NSLock(); var angle: Double?, failure = ""
    xpc_connection_set_event_handler(conn) { event in
        valueLock.withLock {
            guard xpc_get_type(event) == XPC_TYPE_DICTIONARY else { return }
            if let err = xpc_dictionary_get_dictionary(event, "CoreDevice.error"),
               let info = xpc_dictionary_get_dictionary(err, "userInfo"),
               let text = xpc_dictionary_get_string(info, "NSDebugDescription") { failure = String(cString: text); sample.signal() }
            guard let status = xpc_dictionary_get_dictionary(event, "CoreDevice.XPCMessageKey.sideChannelStatus"),
                  let pushing = xpc_dictionary_get_dictionary(status, "pushing"),
                  let elems = xpc_dictionary_get_array(pushing, "elements"), xpc_array_get_count(elems) > 0,
                  let val = xpc_dictionary_get_dictionary(xpc_array_get_dictionary(elems, 0)!, "angle") else { return }
            angle = xpc_dictionary_get_double(val, "value"); sample.signal()
        }
    }
    xpc_connection_resume(conn); defer { xpc_connection_cancel(conn) }
    func xpcArr(_ items: [xpc_object_t]) -> xpc_object_t { let a = xpc_array_create(nil, 0); items.forEach { xpc_array_append_value(a, $0) }; return a }
    let ver = Bundle(path: "/Library/Developer/PrivateFrameworks/CoreDevice.framework")?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "651.31"
    let parts = ver.split(separator: ".").compactMap { UInt64($0) }
    var side = UUID().uuid; let proxy = HIDLink.xpc()
    withUnsafeBytes(of: &side) { xpc_dictionary_set_uuid(proxy, "sideChannel", $0.bindMemory(to: UInt8.self).baseAddress!) }
    xpc_connection_send_message(conn, HIDLink.xpc([
        "CoreDevice.featureIdentifier": feature, "CoreDevice.actionIdentifier": "com.apple.coredevice.action.streamhingeangle",
        "CoreDevice.deviceIdentifier": udid(of: device), "CoreDevice.invocationIdentifier": UUID().uuidString,
        "CoreDevice.coreDeviceVersion": ["components": xpcArr((parts + Array(repeating: 0, count: max(3 - parts.count, 0))).map(xpc_uint64_create)),
                                         "originalComponentsCount": Int64(parts.count), "stringValue": ver],
        "CoreDevice.CoreDeviceDDIProtocolVersion": Int64(0),
        "CoreDevice.input": ["streamProxy": proxy, "actualInput": [
            "updateInterval": xpcArr([xpc_int64_create(0), xpc_uint64_create(100_000_000_000_000_000)]),
            "changeThreshold": ["value": 0.5, "unit": ["symbol": "°", "converter": ["coefficient": 1.0, "constant": 0.0]]],
        ]],
    ]))
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    while !cancelled(), ProcessInfo.processInfo.systemUptime < deadline {
        if sample.wait(timeout: .now() + 0.05) == .success { if let r = valueLock.withLock({ angle }) { return r }; break }
    }
    let reason = valueLock.withLock { failure }
    throw ToolError("The simulator did not give its hinge angle\(reason.isEmpty ? "" : ": \(reason)").")
}
func touchscreens(of device: NSObject) throws -> [String: UInt64] {
    let conn = try simulatorConnection(device, "com.apple.coredevice.feature.remote.universalhidservice")
    xpc_connection_set_event_handler(conn) { _ in }; xpc_connection_resume(conn); defer { xpc_connection_cancel(conn) }
    let reply = xpc_connection_send_message_with_reply_sync(conn, HIDLink.xpc(["isBarrier": false, "payload": ["connectedServices": [:]]]))
    guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY, let services = xpc_dictionary_get_value(reply, "connectedServices"),
          xpc_get_type(services) == XPC_TYPE_ARRAY else { throw ToolError("The simulator did not list its touchscreens.") }
    var targets: [String: UInt64] = [:]
    xpc_array_apply(services) { _, s in
        let sid = xpc_dictionary_get_uint64(s, "_ServiceID")
        if xpc_dictionary_get_uint64(s, "PrimaryUsagePage") == 0x0D, xpc_dictionary_get_uint64(s, "PrimaryUsage") == 0x04,
           sid & ~0xFF == 0x100, sid & 0xFF != 0, let d = xpc_dictionary_get_string(s, "displayUUID") { targets[String(cString: d)] = sid & 0xFF }
        return true
    }
    return targets
}

// MARK: - Keys
let usKeys: [Character: (UInt64, Bool)] = {
    var keys: [Character: (UInt64, Bool)] = ["\n": (40, false), "\t": (43, false), " ": (44, false)]
    for (i, ch) in "abcdefghijklmnopqrstuvwxyz".enumerated() { keys[ch] = (UInt64(4 + i), false); keys[Character(ch.uppercased())] = (UInt64(4 + i), true) }
    for (i, p) in zip("1234567890", "!@#$%^&*()").enumerated() { keys[p.0] = (UInt64(30 + i), false); keys[p.1] = (UInt64(30 + i), true) }
    for (u, p) in [(45, "-_"), (46, "=+"), (47, "[{"), (48, "]}"), (49, "\\|"), (51, ";:"), (52, "'\""), (53, "`~"), (54, ",<"), (55, ".>"), (56, "/?")] {
        keys[p.first!] = (UInt64(u), false); keys[p.last!] = (UInt64(u), true)
    }
    return keys
}()
let namedHIDKeys: [String: UInt64] = [
    "return": 40, "enter": 40, "escape": 41, "esc": 41, "delete": 42, "backspace": 42, "tab": 43, "space": 44, "capslock": 57,
    "home": 74, "pageup": 75, "forwarddelete": 76, "end": 77, "pagedown": 78, "right": 79, "left": 80, "down": 81, "up": 82,
    "f1": 58, "f2": 59, "f3": 60, "f4": 61, "f5": 62, "f6": 63, "f7": 64, "f8": 65, "f9": 66, "f10": 67, "f11": 68, "f12": 69,
]
let hidModifiers: [String: UInt64] = ["ctrl": 0xE0, "control": 0xE0, "shift": 0xE1, "alt": 0xE2, "option": 0xE2, "opt": 0xE2, "cmd": 0xE3, "command": 0xE3]
let hangulInitials = ["r", "R", "s", "e", "E", "f", "a", "q", "Q", "t", "T", "d", "w", "W", "c", "z", "x", "v", "g"]
let hangulVowels = ["k", "o", "i", "O", "j", "p", "u", "P", "h", "hk", "ho", "hl", "y", "n", "nj", "np", "nl", "b", "m", "ml", "l"]
let hangulFinals = ["", "r", "R", "rt", "s", "sw", "sg", "e", "f", "fr", "fa", "fq", "ft", "fx", "fv", "fg", "a", "q", "qt", "t", "T", "d", "w", "c", "z", "x", "v", "g"]
let jamoKeys: [Character: String] = {
    let keys = ["r", "R", "rt", "s", "sw", "sg", "e", "E", "f", "fr", "fa", "fq", "ft", "fx", "fv", "fg", "a", "q", "Q", "qt", "t", "T", "d", "w", "W", "c", "z", "x", "v", "g"]
    var map = Dictionary(uniqueKeysWithValues: zip("ㄱㄲㄳㄴㄵㄶㄷㄸㄹㄺㄻㄼㄽㄾㄿㅀㅁㅂㅃㅄㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ", keys))
    zip("ㅏㅐㅑㅒㅓㅔㅕㅖㅗㅘㅙㅚㅛㅜㅝㅞㅟㅠㅡㅢㅣ", hangulVowels).forEach { map[$0] = $1 }
    return map
}()
func hangulKeys(_ ch: Character) -> String? {
    if let keys = jamoKeys[ch] { return keys }
    guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, (0xAC00...0xD7A3).contains(s.value) else { return nil }
    let i = Int(s.value - 0xAC00)
    return hangulInitials[i / 588] + hangulVowels[i % 588 / 28] + hangulFinals[i % 28]
}
func keyStrokes(_ text: String, korean: Bool) throws -> [(UInt64, Bool)] {
    var strokes: [(UInt64, Bool)] = [], latin = false, hangul = false
    for ch in text {
        if let keys = hangulKeys(ch) { hangul = true; strokes += keys.map { usKeys[$0]! } }
        else if let stroke = usKeys[ch] { if ch.isLetter { latin = true }; strokes.append(stroke) }
        else { throw ToolError("\"\(ch)\" has no key on the US or Korean two-set keyboard. Use the paste action.") }
    }
    if hangul && !korean { throw ToolError("The simulator's keyboard is not Korean, so Hangul keys would type Latin letters. Use the paste action.") }
    if latin && korean { throw ToolError("The simulator's keyboard is Korean, so Latin letters would type Hangul. Use the paste action.") }
    return strokes
}
func keyChord(_ combination: String) throws -> [UInt64] {
    var parts = combination.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
    if combination.hasSuffix("++") || combination == "+" { parts = parts.filter { !$0.isEmpty } + ["+"] }
    guard let key = parts.popLast(), !key.isEmpty else { throw ToolError("No key in \"\(combination)\".") }
    var usages = try parts.map { name -> UInt64 in
        guard let u = hidModifiers[name.lowercased()] else { throw ToolError("Unknown modifier \"\(name)\".") }; return u
    }
    if let u = namedHIDKeys[key.lowercased()] { usages.append(u) }
    else if key.count == 1, let (u, shift) = usKeys[Character(key)] { if shift { usages.append(0xE1) }; usages.append(u) }
    else { throw ToolError("Unknown key \"\(key)\". Use a US keyboard character or one of: \(namedHIDKeys.keys.sorted().joined(separator: ", ")).") }
    return usages
}

// MARK: - Pasteboard
var savedPasteboard: [NSPasteboardItem]?, pasteboardRestore: DispatchWorkItem?, pasteChangeCount = 0
func restorePasteboard(after seconds: Double) {
    pasteboardRestore?.cancel()
    let work = DispatchWorkItem {
        guard let items = savedPasteboard else { return }; savedPasteboard = nil
        guard NSPasteboard.general.changeCount == pasteChangeCount else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects(items)
    }
    pasteboardRestore = work; DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
}
func copyPasteboardItems() -> [NSPasteboardItem] {
    (NSPasteboard.general.pasteboardItems ?? []).map { item in
        let copy = NSPasteboardItem()
        for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
        return copy
    }
}

// MARK: - Tool
struct ShellResult { let status: Int32, output: String }
struct SimulatorScreen { let id, name: String, points: CGSize }
func shell(_ path: String, _ arguments: [String], timeout: Double = 15) -> ShellResult {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path); p.arguments = arguments
    p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return ShellResult(status: -1, output: "") }
    let timer = DispatchWorkItem {
        guard p.isRunning else { return }; p.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); timer.cancel()
    let out = String(decoding: data, as: UTF8.self)
    return p.terminationReason == .uncaughtSignal ? ShellResult(status: -1, output: out + "\nStopped after \(Int(timeout)) seconds.")
                                                  : ShellResult(status: p.terminationStatus, output: out)
}
private func xcrun(_ args: [String]) -> ShellResult { shell("/usr/bin/xcrun", args) }
func builtInScreens(_ id: String) -> [SimulatorScreen] {
    xcrun(["simctl", "io", id, "enumerate"]).output.components(separatedBy: "Screen ID: ").dropFirst().compactMap { block in
        let lines = block.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func val(_ k: String) -> String? { lines.first { $0.hasPrefix(k + ": ") }.map { String($0.dropFirst(k.count + 2)) } }
        let nums = (val("Pixel Size") ?? "").split { !$0.isNumber && $0 != "." }.compactMap { Double($0) }
        guard val("Screen Type") == "Integrated", nums.count == 2, let scale = Double(val("Preferred UI Scale") ?? ""), scale > 0 else { return nil }
        return SimulatorScreen(id: lines[0], name: val("Name") ?? lines[0], points: CGSize(width: nums[0] / scale, height: nums[1] / scale))
    }
}
func simulatorScreenshot(_ id: String, size: CGSize, display: String? = nil, guides: [GuideBox]? = nil, presentation: ActiveScreen? = nil) throws -> String {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("mac-cu-\(id)-\(display ?? "main").png")
    defer { try? FileManager.default.removeItem(at: file) }
    let res = xcrun(["simctl", "io", id, "screenshot"] + (display.map { ["--display=\($0)"] } ?? []) + [file.path])
    guard res.status == 0, let cgImage = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        throw ToolError("No screenshot: \(res.output)")
    }
    if let p = presentation { return try jpegBase64(try simulatorRotatedImage(cgImage, quarterTurns: p.presentationQuarterTurns), size: p.points, guides: guides) }
    let turned = display != nil && (cgImage.width > cgImage.height) != (size.width > size.height)
    return try jpegBase64(cgImage, size: turned ? CGSize(width: size.height, height: size.width) : size, guides: guides)
}
func jpegBase64(_ cgImage: CGImage, size: CGSize, guides: [GuideBox]? = nil) throws -> String {
    guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        throw ToolError("The screenshot could not be made smaller.")
    }
    ctx.interpolationQuality = .high; ctx.draw(cgImage, in: CGRect(origin: .zero, size: size))
    guard let scaled = ctx.makeImage(),
          let jpeg = NSBitmapImageRep(cgImage: guides.map { drawGuides(on: scaled, boxes: $0) } ?? scaled)
              .representation(using: .jpeg, properties: [.compressionFactor: guides == nil ? 0.7 : 0.8]) else {
        throw ToolError("The screenshot could not be made smaller.")
    }
    return jpeg.base64EncodedString()
}
func point(_ arguments: [String: Any], _ x: String, _ y: String) throws -> CGPoint {
    guard let px = arguments.dbl(x), let py = arguments.dbl(y) else {
        throw ToolError("This action needs \(x) and \(y) in points (the pixels of the screenshot action).")
    }
    return CGPoint(x: px, y: py)
}

func simulatorTool(_ arguments: [String: Any]) throws -> [String: Any] {
    let action = arguments.str("action") ?? ""
    if action == "list" {
        let booted = try simulatorDevices().filter(isBooted)
        let users = simulatorCollaborationLines(udids: booted.map(udid(of:)), identity: currentSession?.identity)
        let lines = booted.map { dev -> String in
            let size = screenSize(of: dev), id = udid(of: dev)
            let rt = (dev.value(forKey: "runtime") as? NSObject)?.value(forKey: "name") as? String ?? "?"
            return "\(dev.value(forKey: "name") ?? "?") | \(id) | \(rt) | \(Int(size.width))×\(Int(size.height)) points | \(users[id.uppercased()] ?? "no session uses it")"
        }
        return textResult(lines.isEmpty ? "No simulator is booted." : "Booted simulators (name | UDID | runtime | screen | use):\n" + lines.joined(separator: "\n"))
    }
    if action == "axSnapshot" || action == "axAction" {
        guard let dev = arguments.str("device"), UUID(uuidString: dev) != nil else { throw ToolError("Typed AX commands require an explicit device UDID") }
        if action == "axAction" { guard let wire = arguments.dict("ax") else { throw SimulatorAXWireError.invalidEnvelope }; _ = try SimulatorAXEnvelope(wire) }
    }
    try approve("Simulator", bundleID: "com.apple.iphonesimulator")
    let device = try bootedDevice(arguments.str("device") ?? "")
    let activity = SimulatorToolActivity(arguments: arguments, source: "에이전트 · \(currentSession?.agent ?? "mac-cu")",
                                         connection: currentSession?.activityID, request: currentSession?.activityRequestID)
    var result = try executeSimulatorCommand(arguments, device: device, activity: activity)
    if let identity = currentSession?.identity, identity.pid > 0,
       let notice = simulatorCollaborationNotice(udid: udid(of: device), name: device.value(forKey: "name") as? String ?? "The device",
                                                 mutates: activity.mutatesDevice, identity: identity) {
        result["content"] = (result["content"] as? [[String: Any]] ?? []) + [["type": "text", "text": notice]]
    }
    return result
}

func executeSimulatorCommand(_ arguments: [String: Any], device: NSObject, activity: SimulatorToolActivity) throws -> [String: Any] {
    let id = udid(of: device), mutation = activity.mutatesDevice, window = DispatchQueue.main.sync { simulatorWindows[id] }
    if mutation { invalidateSimulatorObservation(id); SimulatorInspectionHost.invalidate(deviceID: id) }
    DispatchQueue.main.async { [weak window] in window?.commandStarted(activity) }
    do {
        if activity.action == "rotate" || (activity.action == "hinge" && mutation),
           let cleanup = DispatchQueue.main.sync(execute: { window?.takeInputForPoseChange() }),
           !cleanup.keys.isEmpty || !cleanup.contacts.isEmpty {
            let link = try hidLink(for: device)
            cleanup.keys.forEach { link.key($0, down: false) }
            cleanup.contacts.forEach { link.touch($0.0, phase: 2, screen: cleanup.screen, second: $0.1) }
        }
        var result = try simulatorDeviceTool(arguments, device: device, owner: activity.connection)
        if ["hinge", "rotate", "button"].contains(activity.action) { observeSimulator(device, for: 4) }
        if arguments.bool("describe") == true, ["tap", "swipe", "type", "press", "button", "key"].contains(activity.action),
           result.bool("isError") != true, var content = result.dicts("content"), let text = content.first?.str("text") {
            usleep(250_000)
            let description: String
            do {
                let screen = try activeScreen(of: device, readback: displays(of: id))
                description = try describeSimulator(device, screen: screen, query: "", owner: activity.connection,
                                                    full: arguments.str("tree") == "full")
            } catch {
                description = "Describe failed: " + ((error as? ToolError)?.message ?? error.localizedDescription)
            }
            content[0]["text"] = text + "\n\n" + description
            result["content"] = content
        }
        DispatchQueue.main.async { [weak window] in window?.commandFinished(activity, response: result) }
        return result
    } catch {
        if mutation { invalidateSimulatorObservation(id); observeSimulator(device, for: 4) }
        let msg = (error as? ToolError)?.message ?? error.localizedDescription
        DispatchQueue.main.async { [weak window] in window?.commandFinished(activity, response: textResult(msg, isError: true)) }
        throw error
    }
}

private func simulatorDeviceTool(_ arguments: [String: Any], device: NSObject, owner: UUID?) throws -> [String: Any] {
    let action = arguments.str("action") ?? "", id = udid(of: device), started = ProcessInfo.processInfo.systemUptime
    let raw = simulatorCommandNeedsActiveScreen(action) ? displays(of: id) : nil
    let screen = try simulatorCommandNeedsActiveScreen(action) ? activeScreen(of: device, readback: raw) : nil
    let size = screen?.points ?? screenSize(of: device), target = arguments.str("target") ?? ""
    let timeout = arguments.dbl("timeout"), seconds = arguments.dbl("seconds")
    func clamp(_ v: Double?, _ d: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v ?? d, lo), hi) }
    func reply(_ text: String, structured: [String: Any], isError: Bool = false) -> [String: Any] {
        var out = textResult(text, isError: isError); out["structuredContent"] = structured; return out
    }
    let scopeDict: [String: Any] = ["device": id, "screen": screen?.id ?? "main", "rotation": screen?.rotation ?? "rot0",
                                    "guestRotation": screen?.guestRotation ?? "rot0", "width": size.width, "height": size.height]
    let shownDesc = screen.map { "\($0.name) (screen \($0.id), \(Int($0.points.width))×\(Int($0.points.height)) points, host \($0.rotation), guest \($0.guestRotation))" } ?? "none"
    if (action == "tap" || action == "press"), arguments["inspectionElement"] != nil {
        guard let scope = arguments.dict("inspectionScope"), NSDictionary(dictionary: scopeDict).isEqual(to: scope) else {
            throw ToolError("선택한 기기 화면이나 방향이 바뀌었습니다. 화면 요소를 새로 읽으세요.")
        }
    }

    switch action {
    case "screenshot":
        let name = device.value(forKey: "name") ?? id, screens = builtInScreens(id)
        var guides: [GuideBox]?, guideList: [[String: Any]] = []
        if arguments.bool("guides") ?? false {
            let elements = try simulatorElements(device, screen: screen)
            let all = guideBoxes(elements.map { $0.offScreen ? nil : $0.frame }, within: CGRect(origin: .zero, size: size))
            guides = Array(all.prefix(maxGuideBoxes))
            let lines = guides!.map { "\($0.number) " + elements[$0.number].line }
            guideList = [["type": "text", "text": "Guides: rulers, a 100 px grid and numbered boxes on the picture" +
                (all.count > maxGuideBoxes ? " for the first \(maxGuideBoxes) elements" : "") +
                ". Boxes (number, role, label, id, value, center x,y in points, size):\n" + lines.joined(separator: "\n")]]
        }
        if screens.count < 2 {
            return ["content": [
                ["type": "text", "text": "Screenshot of \(name): \(Int(size.width))×\(Int(size.height)) points. Its pixels are the x and y of tap and swipe."],
                ["type": "image", "data": try simulatorScreenshot(id, size: size, guides: guides), "mimeType": "image/jpeg"],
            ] + guideList]
        }
        var content: [[String: Any]] = [["type": "text", "text": "\(name) has \(screens.count) built-in screens: one picture for each. A screen that is off is black. tap, swipe and describe use the screen that is on\(screen.map { " (\($0.name))" } ?? ""): \(Int(size.width))×\(Int(size.height)) points."]]
        for pic in screens {
            let used = screen.map { pic.id == $0.id } ?? (pic.points == size)
            content.append(["type": "text", "text": "Screen \(pic.id) \(pic.name)\(used ? " (on: its pixels are the x and y of tap and swipe)" : ""):"])
            content.append(["type": "image", "data": try simulatorScreenshot(id, size: pic.points, display: pic.id, guides: used ? guides : nil, presentation: used ? screen : nil), "mimeType": "image/jpeg"])
        }
        return ["content": content + guideList]
    case "axSnapshot":
        _ = try SimulatorInspectionHost.prepare(device: device, screen: screen)
        let snap = try simulatorAXHostSnapshot(device, deviceID: id, screen: screen)
        return reply("AX snapshot captured; guest operations require qualification", structured: ["inspection": [
            "pid": (snap["target"] as? [String: Any])?["pid"] ?? 0, "elements": snap["nodes"] ?? [], "scope": scopeDict, "axSnapshot": snap]])
    case "axAction":
        _ = try SimulatorInspectionHost.prepare(device: device, screen: screen)
        guard let env = arguments.dict("ax") else { throw SimulatorAXWireError.invalidEnvelope }
        let res = try simulatorAXHostAction(env, deviceID: id)
        return reply("AX: \(res["state"] ?? "unknown") · \(res["delivery"] ?? "unknown")", structured: [
            "axResult": res, "axBinding": ["captureID": env["captureID"] ?? "", "nodeID": env["nodeID"] ?? ""]])
    case "describe":
        guard arguments.bool("inspection") == true else {
            return textResult(try describeSimulator(device, screen: screen, query: arguments.str("query") ?? "",
                                                    owner: owner, full: arguments.str("tree") == "full"))
        }
        let pid = try simulatorFrontPid(device); var hitTest = false
        let els = try simulatorElements(device, screen: screen) { _, objs in hitTest = objs.first?.responds(to: NSSelectorFromString("accessibilityHitTest:")) ?? false }
        guard try simulatorFrontPid(device) == pid else { throw ToolError("조회 중 전면 앱이 바뀌었습니다. 다시 읽으세요.") }
        return reply("화면 요소 \(els.count)개를 읽었습니다.", structured: ["inspection": [
            "pid": Int(pid), "app": processName(pid), "elements": els.map(\.inspectionData), "scope": scopeDict,
            "selectionMethod": "normalized AX frame candidates", "hitTestSelectorAvailable": hitTest]])
    case "press":
        if let sel = arguments.dict("inspectionElement"), let pid = arguments["inspectionPid"] as? Int {
            try pressSimulatorInspectionElement(device, screen: screen, selected: sel, pid: pid)
            return textResult("선택한 요소의 접근성 실행(AXPress)을 완료했습니다. 터치는 보내지 않았습니다.")
        }
        guard !target.isEmpty else { throw ToolError("press needs target: a label, id or value.") }
        return textResult("Pressed \(try pressSimulatorElement(device, screen: screen, target: target).line) with the accessibility press action.")
    case "wait":
        guard !target.isEmpty else { throw ToolError("wait needs target: a label, id or value to wait for.") }
        let (found, matches) = try waitForSimulatorElement(device, screen: screen, target: target, seconds: clamp(timeout, 10, 0, 60))
        let others = matches.count > 1 ? "\n\(matches.count - 1) more match:\n" + matches.dropFirst().map(\.line).joined(separator: "\n") : ""
        return textResult("Found: \(found.line)\(others)")
    case "window": return textResult(try simulatorWindowAction(device, active: screen, close: arguments.bool("close") ?? false))
    case "gesture": return textResult(try runSimulatorGesture(arguments: arguments, device: device, screen: screen, cancelled: { currentSession?.requestCancelled ?? false }))
    case "hinge":
        guard screen?.foldable == true else { throw ToolError("This simulator has one screen and no hinge.") }
        let state = (arguments.str("state") ?? "").lowercased()
        guard let deg = arguments.dbl("degrees") ?? ["closed": 0.0, "open": 180.0][state] else {
            if !state.isEmpty { throw ToolError("state is closed or open.") }
            return textResult("Hinge at \(try hingeAngle(of: device))°. The screen that is on: \(shownDesc).")
        }
        guard (0...180).contains(deg) else { throw ToolError("degrees is 0 (closed) to 180 (open flat).") }
        let from = try hingeAngle(of: device)
        if ProcessInfo.processInfo.systemUptime - started < 0.5, simulatorHingeAlreadySatisfied(target: deg, angle: from, primary: screen?.primary) {
            return reply("Hinge already at \(from)°. Active screen verified: \(shownDesc). No motion was sent.",
                         structured: ["hinge": ["requestedDegrees": deg, "observedDegrees": from, "alreadySatisfied": true, "confirmationPending": false]])
        }
        let link = try hidLink(for: device); observeSimulator(device, for: 6)
        let steps = max(1, Int((abs(deg - from) / 3).rounded(.up)))
        for s in 1...steps { try link.deviceControl("hinge-slider-control", "range", from + (deg - from) * Double(s) / Double(steps)); usleep(16_000) }
        for _ in 0..<10 { try link.deviceControl("hinge-slider-control", "range", deg); usleep(50_000) }
        invalidateSimulatorObservation(id)
        return reply("Delivered continuous hinge motion to \(deg)° and the endpoint hold. Actual angle/display confirmation is pending; read hinge or inspect the LCD for observed state.",
                     structured: ["hinge": ["requestedDegrees": deg, "delivered": true, "alreadySatisfied": false, "confirmationPending": true]])
    case "rotate":
        let dir = arguments.str("direction"), absPose = arguments.str("orientation").flatMap { SimulatorOrientation(rawValue: $0.lowercased()) }
        guard (["clockwise", "counterclockwise"].contains(dir ?? "") && arguments["orientation"] == nil) || (dir == nil && absPose != nil) else {
            throw ToolError("orientation is one of: portrait, landscape-left, landscape-right, upside-down.")
        }
        guard let before = raw.flatMap(SimulatorRotationObservation.read) else {
            throw ToolError("Cannot read the active display before rotating. No orientation request was sent.")
        }
        let link = before.foldable ? try hidLink(for: device) : nil
        var state = simulatorRotationStates[id] ?? SimulatorRotationState(); state.observe(before)
        let assumedPortrait = dir != nil && state.reference == nil, origin = state.reference ?? .portrait
        let targetPose = absPose ?? (dir == "counterclockwise" ? origin.counterclockwise : origin.clockwise)
        let signedTurns = origin.signedQuarterTurns(to: targetPose, direction: dir)
        try state.deliver(targetPose, after: before, presentsDevice: true) {
            if let link { try link.deviceControl("orientation-picker-control", "enum", targetPose.picker) }
            else {
                let res = xcrun(["devicectl", "device", "orientation", "set", "--device", id, targetPose.devicectl, "--quiet"])
                guard res.status == 0 else { throw ToolError("devicectl could not send the orientation: \(res.output)") }
            }
        }
        simulatorRotationStates[id] = state; simulatorObserver(id).invalidate()
        if let raw, let presented = try simulatorScreen(raw, targets: touchscreenTargets[id] ?? [:], pose: state.presentation) {
            let w = DispatchQueue.main.sync { simulatorWindows[id] }
            DispatchQueue.main.async { [weak w] in if let w, simulatorWindows[id] === w { w.presentRotation(presented, signedQuarterTurns: signedTurns) } }
        }
        let basis = assumedPortrait ? " No reliable starting pose was available; this relative request used portrait as its starting reference." : ""
        return reply("Delivered orientation request \(targetPose.rawValue). Guest orientation confirmation is pending; the last observed framebuffer was \(before.rotation).\(basis) The front app turns only to the orientations it supports.",
                     structured: ["rotation": ["requestedOrientation": targetPose.rawValue, "screenConfirmed": false, "assumedPortrait": assumedPortrait,
                                               "screenChanged": false, "delivered": true, "confirmationPending": true, "screenOrientation": before.rotation,
                                               "presentationOrientation": targetPose.screenRotation(inner: before.foldable && !before.primary), "signedQuarterTurns": signedTurns]])
    case "views":
        let bundle = arguments.str("app") ?? "", pid: Int32
        if bundle.isEmpty { pid = try simulatorFrontPid(device) }
        else {
            let line = xcrun(["simctl", "spawn", id, "launchctl", "list"]).output.split(separator: "\n").first { $0.contains("UIKitApplication:\(bundle)[") }
            pid = line.flatMap { Int32($0.split(separator: "\t").first ?? "") } ?? 0
            guard pid > 0 else { throw ToolError("\(bundle) is not running in the simulator. Launch it first.") }
        }
        let cap = try simulatorViews(pid: pid, deviceID: id, query: arguments.str("query") ?? "")
        return reply(cap.content["text"] as? String ?? cap.content["message"] as? String ?? "UIKit capture unavailable.",
                     structured: ["viewCapture": cap.content], isError: cap.status != .success)
    default: break
    }

    let link = try hidLink(for: device)
    switch action {
    case "tap":
        let at: CGPoint, note: String
        if let sel = arguments.dict("inspectionElement") {
            guard let expectedPid = arguments["inspectionPid"] as? Int, Int(try simulatorFrontPid(device)) == expectedPid else {
                throw ToolError("전면 앱이 바뀌었습니다. 화면 요소를 새로 읽으세요.")
            }
            let matches = try simulatorElements(device, screen: screen).filter { NSDictionary(dictionary: $0.inspectionData).isEqual(to: simulatorAXLegacyRow(sel)) }
            guard matches.count == 1, let found = matches.first, found.inside, found.enabled != false, found.frame.width > 0, found.frame.height > 0 else {
                throw ToolError("선택 이후 화면 요소가 바뀌었거나 대상을 구분할 수 없습니다. 화면 요소를 새로 읽고 다시 선택하세요.")
            }
            at = found.center; note = " (선택한 요소: \(found.line))"
        } else if arguments["x"] == nil, !target.isEmpty {
            let (found, matches) = try waitForSimulatorElement(device, screen: screen, target: target, seconds: clamp(timeout, 5, 0, 60))
            at = found.center; note = " (\(found.line)\(matches.count > 1 ? "; \(matches.count) elements match, this is the first (wholly on screen first, then tree order)" : ""))"
        } else { at = try point(arguments, "x", "y"); note = "" }
        link.touch(at, phase: 0, screen: screen); usleep(UInt32(clamp(seconds, 0.05, 0.02, 10) * 1_000_000)); link.touch(at, phase: 2, screen: screen)
        if savedPasteboard != nil { restorePasteboard(after: 2) }
        return textResult("Tapped at \(Int(at.x)), \(Int(at.y))\(screen.map { " on \($0.name)" } ?? "")\(note).")
    case "swipe":
        let from = try point(arguments, "x", "y"), to = try point(arguments, "to_x", "to_y"), steps = 12, dur = clamp(seconds, 0.3, 0.05, 10)
        link.touch(from, phase: 0, screen: screen)
        for s in 1...steps {
            let t = CGFloat(s) / CGFloat(steps); usleep(UInt32(dur / Double(steps) * 1_000_000))
            link.touch(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), phase: 1, screen: screen)
        }
        link.touch(to, phase: 2, screen: screen)
        return textResult("Swiped from \(Int(from.x)), \(Int(from.y)) to \(Int(to.x)), \(Int(to.y))\(screen.map { " on \($0.name)" } ?? "").")
    case "type":
        let value = arguments.str("text") ?? "", mode = keyboardInputMode(id)
        for (u, shift) in try keyStrokes(value, korean: mode.hasPrefix("ko")) { link.chord(shift ? [0xE1, u] : [u]) }
        return textResult("Typed \(value.count) characters as keys (keyboard \(mode.isEmpty ? "unknown" : mode)).")
    case "crown":
        guard ((device.value(forKey: "runtime") as? NSObject)?.value(forKey: "name") as? String ?? "").lowercased().contains("watch") else {
            throw ToolError("crown is for an Apple Watch simulator.")
        }
        let amount = arguments.dbl("amount") ?? 60; link.crown(amount)
        return textResult("Turned the Digital Crown by \(Int(amount)) (positive scrolls the content down, negative up). Check with screenshot.")
    case "key": let combo = arguments.str("key") ?? ""; link.chord(try keyChord(combo)); return textResult("Pressed \(combo).")
    case "button":
        let name = (arguments.str("button") ?? "").lowercased()
        guard let usage = ["home": UInt64(0x40), "lock": 0x30, "side": 0x30, "siri": 0xCF][name] else { throw ToolError("button is one of: home, lock, side, siri.") }
        let before = name == "home" ? try? simulatorFrontPid(device) : nil
        link.button(page: 0x0C, usage: usage, down: true); usleep(UInt32(clamp(seconds, 0.1, 0.05, 10) * 1_000_000)); link.button(page: 0x0C, usage: usage, down: false)
        guard let before else { return textResult("Pressed the \(name) button.") }
        var front = before; for _ in 0..<12 where front == before { usleep(250_000); front = (try? simulatorFrontPid(device)) ?? before }
        return textResult("Pressed the home button. Front app: \(processName(front))\(front == before ? " (unchanged after 3 s: it was already the home screen, or the screen changed within it)" : "").")
    case "paste":
        let value = arguments.str("text") ?? ""; guard !value.isEmpty else { throw ToolError("paste needs text.") }
        DispatchQueue.main.sync {
            if savedPasteboard == nil { savedPasteboard = copyPasteboardItems() }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string)
            pasteChangeCount = NSPasteboard.general.changeCount
        }
        usleep(1_000_000)
        let inserted: Bool
        do { inserted = try pasteThroughSimulatorEditMenu(device, screen: screen, link: link) } catch { restorePasteboard(after: 0); throw error }
        if !inserted { link.chord([0xE3, 25]) }
        restorePasteboard(after: 60)
        return textResult(inserted
            ? "Selected Paste in the native input edit menu, preserving its selection. If iOS asks to allow the paste, tap Allow Paste. The Mac pasteboard will be restored after that tap or 60 seconds."
            : "Put the text on the Mac pasteboard (the simulators get it from there) and pressed cmd+V. iOS asks the app to allow the paste (\"Allow Paste\", \"붙여넣기 허용\"): take a screenshot and tap that button. The Mac pasteboard holds the text too until 2 seconds after that tap (or 60 seconds), then mac-cu puts the user's back.")
    default: throw ToolError("Unknown simulator action \"\(action)\".")
    }
}
