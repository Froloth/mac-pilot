// Raw UniversalHID digitizer reports: IndigoDigitizerEvent itself has only two contact fields.
import AppKit
import XPC

struct GestureContact { let id: Int, point: CGPoint, touching: Bool }

private func gestureXPC(_ entries: [String: Any] = [:]) -> xpc_object_t {
    let d = xpc_dictionary_create(nil, nil, 0)
    for (k, v) in entries {
        switch v {
        case let s as String: xpc_dictionary_set_string(d, k, s)
        case let b as Bool: xpc_dictionary_set_bool(d, k, b)
        case let u as UInt64: xpc_dictionary_set_uint64(d, k, u)
        case let data as Data: data.withUnsafeBytes { xpc_dictionary_set_data(d, k, $0.baseAddress!, data.count) }
        case let sub as [String: Any]: xpc_dictionary_set_value(d, k, gestureXPC(sub))
        case let obj as xpc_object_t: xpc_dictionary_set_value(d, k, obj)
        default: break
        }
    }
    return d
}

// shortcut: this is the Xcode 27.2 report layout; recheck the shipped descriptor after a layout change.
func gestureHIDReport(_ contacts: [GestureContact], screen: ActiveScreen?, size: CGSize, timestamp: UInt64) throws -> Data {
    guard contacts.count <= 3, Set(contacts.map(\.id)).count == contacts.count, contacts.allSatisfy({ (1...3).contains($0.id) }) else {
        throw ToolError("A gesture report needs at most three distinct contact ids, from 1 to 3.")
    }
    guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
        throw ToolError("The simulator has no valid screen size for gestures.")
    }
    var bytes = [UInt8](repeating: 0, count: 58)
    (bytes[0], bytes[1], bytes[2]) = (9, UInt8(contacts.count), 5)
    for (slot, c) in contacts.sorted(by: { $0.id < $1.id }).enumerated() {
        let at = screen?.normalized(c.point) ?? CGPoint(x: c.point.x / size.width, y: c.point.y / size.height)
        guard at.x.isFinite, at.y.isFinite, (0...1).contains(at.x), (0...1).contains(at.y) else {
            throw ToolError("Gesture contact \(c.id) is outside the simulator screen.")
        }
        let off = 3 + slot * 5
        bytes[off] = UInt8(c.id - 1) | (c.touching ? 0xC0 : 0)
        for (axis, v) in [at.x, at.y].enumerated() {
            let coord = UInt16((v * 65535).rounded())
            bytes[off + 1 + axis * 2] = UInt8(truncatingIfNeeded: coord)
            bytes[off + 2 + axis * 2] = UInt8(truncatingIfNeeded: coord >> 8)
        }
        bytes[40 + c.id - 1] = UInt8(c.id)
    }
    for byte in 0..<8 { bytes[45 + byte] = UInt8(truncatingIfNeeded: timestamp >> (byte * 8)) }
    return Data(bytes)
}

final class GestureHIDLink {
    private let deviceID: String, connection: xpc_connection_t, size: CGSize, simulatorConnectionOwned: Bool
    private let queue = DispatchQueue(label: "mac-cu.gesture-hid", autoreleaseFrequency: .workItem), lock = NSLock()
    private let externalSend: ((xpc_object_t, xpc_object_t) -> Void)?
    private let externalReply: ((xpc_object_t, xpc_object_t, String) throws -> xpc_object_t)?
    private var failure: String?, services: [UInt64: String] = [:], mainService: UInt64?, lastService: UInt64?
    private var lastScreen: ActiveScreen?, active: [GestureContact] = [], warmed: Set<UInt64> = []

    init(device: NSObject) throws {
        (deviceID, size, externalSend, externalReply, simulatorConnectionOwned) = (udid(of: device), screenSize(of: device), nil, nil, true)
        connection = try simulatorConnection(device, "com.apple.coredevice.feature.remote.universalhidservice")
        xpc_connection_set_target_queue(connection, queue)
        xpc_connection_set_event_handler(connection) { [weak self] event in
            if let self, let reason = Self.error(in: event) { self.lock.withLock { if self.failure == nil { self.failure = reason } } }
        }
        xpc_connection_resume(connection)
        do {
            let rep = try reply(to: message(["connectedServices": [:]]), operation: "list gesture touchscreens")
            guard let listed = xpc_dictionary_get_array(rep, "connectedServices") else {
                throw ToolError("The simulator did not list its gesture touchscreens.")
            }
            xpc_array_apply(listed) { _, s in
                if xpc_get_type(s) == XPC_TYPE_DICTIONARY,
                   xpc_dictionary_get_uint64(s, "PrimaryUsagePage") == 0x0D, xpc_dictionary_get_uint64(s, "PrimaryUsage") == 0x04 {
                    self.services[xpc_dictionary_get_uint64(s, "_ServiceID")] = xpc_dictionary_get_string(s, "displayUUID").map { String(cString: $0) } ?? ""
                }
                return true
            }
            guard !services.isEmpty else { throw ToolError("The simulator has no UniversalHID touchscreen for gestures.") }
            let integrated = (displays(of: udid(of: device)) ?? []).filter { ($0["type"] as? [String: Any])?["integrated"] != nil }
            let display = integrated.count == 1 ? integrated.first : integrated.first { $0["active"] as? Bool == true }
            if let uid = display?["uniqueId"] as? String {
                mainService = services.first { $0.value.caseInsensitiveCompare(uid) == .orderedSame }?.key
            }
        } catch { xpc_connection_cancel(connection); throw error }
    }
    init(externalConnection connection: xpc_object_t, size: CGSize, deviceID: String, services: [UInt64: String], mainService: UInt64? = nil,
         send: @escaping (xpc_object_t, xpc_object_t) -> Void, reply: @escaping (xpc_object_t, xpc_object_t, String) throws -> xpc_object_t) {
        (self.connection, self.size, self.deviceID, self.services, self.mainService, self.externalSend, self.externalReply, self.simulatorConnectionOwned) =
            (connection, size, deviceID, services, mainService, send, reply, false)
    }
    deinit { if simulatorConnectionOwned { xpc_connection_cancel(connection) } }

    func send(_ contacts: [GestureContact], screen: ActiveScreen?) throws {
        let svc = try service(for: screen)
        if let prev = lastService, prev != svc, !active.isEmpty {
            throw ToolError("The simulator screen changed during a gesture. Release the contacts and start again.")
        }
        let ids = Set(contacts.map(\.id))
        let lifts = active.filter { !ids.contains($0.id) }.map { GestureContact(id: $0.id, point: $0.point, touching: false) }
        try sendReport(contacts + lifts, screen: screen, service: svc)
    }
    func reset(screen: ActiveScreen?) throws {
        let svc = try lastService ?? self.service(for: screen)
        defer { active = []; lastService = nil; lastScreen = nil; if simulatorConnectionOwned { showSimulatorTouches(deviceID, contacts: [], screen: screen) } }
        var releaseError: Error?
        if !active.isEmpty {
            do { try sendReport(active.map { GestureContact(id: $0.id, point: $0.point, touching: false) }, screen: lastScreen, service: svc) }
            catch { releaseError = error }
        }
        transmit(message(["resetGestureState": ["_0": svc]]))
        _ = try reply(to: message(barrier: true), operation: "acknowledge a gesture report")
        if let releaseError { throw releaseError }
        if simulatorConnectionOwned, !warmed.contains(svc) {
            try sendReport([GestureContact(id: 1, point: .zero, touching: false)], screen: screen, service: svc)
            Thread.sleep(forTimeInterval: 1); warmed.insert(svc)
        }
    }
    private func transmit(_ msg: xpc_object_t) {
        if let externalSend { externalSend(connection, msg) } else { xpc_connection_send_message(connection, msg) }
    }
    private func service(for screen: ActiveScreen?) throws -> UInt64 {
        let expected = 0x100 | (screen?.target ?? 0)
        if screen?.foldable != true, let mainService { return mainService }
        if services[expected] != nil { return expected }
        if screen?.foldable != true, services.count == 1, let only = services.keys.first { return only }
        let listed = services.sorted(by: { $0.key < $1.key })
            .map { "0x\(String($0.key, radix: 16)) (display \($0.value.isEmpty ? "unknown" : $0.value))" }.joined(separator: ", ")
        throw ToolError("The simulator screen has no matching UniversalHID touchscreen for gestures: expected 0x\(String(expected, radix: 16)); available: \(listed).")
    }
    private func sendReport(_ contacts: [GestureContact], screen: ActiveScreen?, service: UInt64) throws {
        let report = try gestureHIDReport(contacts, screen: screen, size: size, timestamp: mach_absolute_time())
        (lastService, lastScreen, active) = (service, screen, contacts)
        transmit(message(["send": ["_0": report, "_1": service]]))
        _ = try reply(to: message(barrier: true), operation: "acknowledge a gesture report")
        active = contacts.filter(\.touching)
        if simulatorConnectionOwned { showSimulatorTouches(deviceID, contacts: contacts, screen: screen) }
    }
    private func message(_ payload: [String: Any]? = nil, barrier: Bool = false) -> xpc_object_t {
        var entries: [String: Any] = ["messageType": "Request", "isBarrier": barrier]
        if let payload { entries["payload"] = payload }
        return gestureXPC(entries)
    }
    private func reply(to message: xpc_object_t, operation: String) throws -> xpc_object_t {
        if let externalReply { return try externalReply(connection, message, operation) }
        if let reason = lock.withLock({ failure }) { throw ToolError("Simulator gesture HID: \(reason)") }
        let done = DispatchSemaphore(value: 0); var result: xpc_object_t?
        xpc_connection_send_message_with_reply(connection, message, queue) { result = $0; done.signal() }
        guard done.wait(timeout: .now() + 2) == .success, let result else { throw ToolError("The simulator did not \(operation) within 2 seconds.") }
        if let reason = Self.error(in: result) ?? lock.withLock({ failure }) { throw ToolError("Simulator gesture HID: \(reason)") }
        guard xpc_get_type(result) == XPC_TYPE_DICTIONARY else { throw ToolError("The simulator gave an invalid gesture HID reply.") }
        return result
    }
    private static func error(in event: xpc_object_t) -> String? {
        if xpc_get_type(event) == XPC_TYPE_ERROR {
            return xpc_dictionary_get_string(event, XPC_ERROR_KEY_DESCRIPTION).map { String(cString: $0) } ?? "connection failed"
        }
        guard xpc_get_type(event) == XPC_TYPE_DICTIONARY,
              let err = xpc_dictionary_get_value(event, "CoreDevice.error") ?? xpc_dictionary_get_value(event, "error") else { return nil }
        let desc = xpc_copy_description(err); defer { free(desc) }; return String(cString: desc)
    }
}
