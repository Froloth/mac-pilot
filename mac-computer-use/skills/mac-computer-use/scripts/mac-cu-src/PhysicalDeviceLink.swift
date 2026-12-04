import Foundation
import Darwin
import XPC

enum PhysicalDeviceError: Error, CustomStringConvertible {
    case frameworkMissing(String), symbolMissing(String), noSuchDevice(String), unavailable(String), connectionRefused(String)
    var description: String {
        switch self {
        case .frameworkMissing(let p): return "CoreDevice unavailable: framework missing: \(p). Install or select a supported Xcode."
        case .symbolMissing(let p): return "CoreDevice unavailable: symbol missing: \(p). Select a supported Xcode version."
        case .noSuchDevice(let id): return "No such device: \(id)"
        case .unavailable(let d): return "Device not connected or unavailable: \(d)"
        case .connectionRefused(let d): return "Device connection refused: \(d)"
        }
    }
}

struct PhysicalDeviceInfo {
    let identifier: UUID, name: String
    let model: String?, osVersion: String?, transport: String?, connectionState: String?, pairingState: String?
    var tunnelState: String? = nil, hardwareUDID: String? = nil, isAppleWatch = false, isIPad = false
}

enum InProcessCoreDevice: Equatable { case available, unavailable(String) }

private final class PhysicalManagerShim {
    @_silgen_name("$s10CoreDevice0B7ManagerC7devicesSDy10Foundation4UUIDVAA06RemoteB0CGvgTj") func devices() -> [UUID: AnyObject]
}
private struct PhysicalPeerExistential { var object, witness: UInt }
private final class PhysicalDeviceShim {
    @_silgen_name("$s10CoreDevice06RemoteB0C11descriptionSSvg") func describe() -> String
    @_silgen_name("$s10CoreDevice06RemoteB0C13xpcConnection22forFeatureIdentifiedBy7Mercury07XPCPeerE0_pSS_tYaKF")
    func connection(_ feature: String) async throws -> PhysicalPeerExistential
}
@_silgen_name("$s10CoreDevice0B7ManagerC6sharedACvgZ") private func physicalSharedManager() -> AnyObject

final class PhysicalHIDLink {
    enum Barrier: Equatable { case acknowledged, failed(String), timedOut, unsupported }
    private static let replyQueue = DispatchQueue(label: "mac-cu.device.barrier", autoreleaseFrequency: .workItem)
    private let peer: AnyObject
    let connection: xpc_object_t
    fileprivate init(peer: AnyObject, connection: xpc_object_t) { self.peer = peer; self.connection = connection }
    private static func sym(_ name: String) -> UnsafeMutableRawPointer? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) }

    func send(_ message: xpc_object_t) -> Bool {
        guard let fn = Self.sym("xpc_remote_connection_send_message") else { return false }
        unsafeBitCast(fn, to: (@convention(c) (xpc_object_t, xpc_object_t) -> Void).self)(connection, message)
        return true
    }
    func barrier(timeout: Double) -> Barrier {
        typealias Handler = @convention(block) (xpc_object_t) -> Void
        guard let fn = Self.sym("xpc_remote_connection_send_message_with_reply") else { return .unsupported }
        let sendWithReply = unsafeBitCast(fn, to: (@convention(c) (xpc_object_t, xpc_object_t, DispatchQueue, @escaping Handler) -> Void).self)
        let done = DispatchSemaphore(value: 0), reply = PhysicalBox<xpc_object_t>()
        sendWithReply(connection, Self.barrierMessage(), Self.replyQueue) { reply.value = $0; done.signal() }
        guard done.wait(timeout: .now() + timeout) == .success, let ev = reply.value else { return .timedOut }
        if xpc_get_type(ev) == XPC_TYPE_ERROR {
            return .failed(xpc_dictionary_get_string(ev, XPC_ERROR_KEY_DESCRIPTION).map { String(cString: $0) } ?? "connection error")
        }
        guard xpc_get_type(ev) == XPC_TYPE_DICTIONARY else { return .failed("unexpected reply") }
        if let err = xpc_dictionary_get_value(ev, "errorContainer") { return .failed(String(String(describing: err).prefix(200))) }
        return .acknowledged
    }
    static func barrierMessage() -> xpc_object_t {
        let msg = xpc_dictionary_create(nil, nil, 0); xpc_dictionary_set_bool(msg, "isBarrier", true); return msg
    }
}

final class PhysicalDeviceLink {
    typealias OpenFramework = (String) -> UnsafeMutableRawPointer?
    typealias FindSymbol = (UnsafeMutableRawPointer, String) -> UnsafeMutableRawPointer?
    private static let path = "/Library/Developer/PrivateFrameworks/CoreDevice.framework/CoreDevice"
    private static let peerProtocol = "$s7Mercury17XPCPeerConnectionMp"
    static let symbols = [
        "$s10CoreDevice0B7ManagerC6sharedACvgZ", "$s10CoreDevice0B7ManagerC7devicesSDy10Foundation4UUIDVAA06RemoteB0CGvgTj",
        "$s10CoreDevice06RemoteB0C11descriptionSSvg",
        "$s10CoreDevice06RemoteB0C13xpcConnection22forFeatureIdentifiedBy7Mercury07XPCPeerE0_pSS_tYaKF",
        "$s10CoreDevice06RemoteB0C13xpcConnection22forFeatureIdentifiedBy7Mercury07XPCPeerE0_pSS_tYaKFTu", peerProtocol,
    ]
    static let inProcessSymbols = physicalInProcessSymbols
    static let openProtocols = [
        "$s10CoreDevice25CaptureScreenshotProtocolMp", "$s10CoreDevice17LockStateProtocolMp",
        "$s10CoreDevice19DisplayInfoProtocolMp", "$s10CoreDevice0B18CapabilityProtocolMp",
    ]
    static func protocolIsClassBound(_ d: UnsafeMutableRawPointer) -> Bool { d.load(as: UInt32.self) & (1 << 16) == 0 }

    private let openFramework: OpenFramework, findSymbol: FindSymbol, imagesBound: () -> Bool, protocolTypeMismatch: () -> String?
    private var frameworkHandle: UnsafeMutableRawPointer?, inProcess: InProcessCoreDevice?
    private let frameworkLock = NSLock()
    var log: (String) -> Void = { FileHandle.standardError.write(Data(("mac-cu: " + $0 + "\n").utf8)) }

    init(openFramework: @escaping OpenFramework = { dlopen($0, RTLD_LAZY | RTLD_LOCAL) },
         findSymbol: @escaping FindSymbol = { dlsym($0, $1) },
         imagesBound: @escaping () -> Bool = coreDeviceImagesBound,
         protocolTypeMismatch: @escaping () -> String? = coreDeviceProtocolTypeMismatch) {
        self.openFramework = openFramework; self.findSymbol = findSymbol
        self.imagesBound = imagesBound; self.protocolTypeMismatch = protocolTypeMismatch
    }
    private func checkedHandle() throws -> UnsafeMutableRawPointer {
        guard let h = frameworkHandle ?? openFramework(Self.path) else { throw PhysicalDeviceError.frameworkMissing(Self.path) }
        frameworkHandle = h
        if let m = Self.symbols.first(where: { findSymbol(h, $0) == nil }) { throw PhysicalDeviceError.symbolMissing(m) }
        guard imagesBound() else { throw PhysicalDeviceError.frameworkMissing("\(Self.path) (not bound at launch)") }
        guard let desc = findSymbol(h, Self.peerProtocol), Self.protocolIsClassBound(desc) else {
            throw PhysicalDeviceError.unavailable("unsupported Mercury peer ABI")
        }
        return h
    }
    private func checkedManager() throws -> PhysicalManagerShim {
        try frameworkLock.withLock { _ = try checkedHandle(); return unsafeBitCast(physicalSharedManager(), to: PhysicalManagerShim.self) }
    }
    func inProcessCheck() -> InProcessCoreDevice {
        let (result, first): (InProcessCoreDevice, Bool) = frameworkLock.withLock {
            if let inProcess { return (inProcess, false) }
            let diff = "The installed Xcode differs from the one mac-cu was built for.", out: InProcessCoreDevice
            do {
                let h = try checkedHandle()
                if let m = Self.inProcessSymbols.first(where: { findSymbol(h, $0) == nil }) {
                    out = .unavailable("CoreDevice symbol missing: \(m). \(diff)")
                } else if let b = Self.openProtocols.first(where: { Self.protocolIsClassBound(findSymbol(h, $0)!) }) {
                    out = .unavailable("CoreDevice protocol \(b) became class-bound. \(diff)")
                } else if let mm = protocolTypeMismatch() { out = .unavailable("CoreDevice ABI changed: \(mm).") }
                else { out = .available }
            } catch { out = .unavailable("\(error)") }
            inProcess = out; return (out, true)
        }
        if first, case .unavailable(let reason) = result {
            log("in-process CoreDevice disabled for this process; screenshots and device state use devicectl. \(reason)")
        }
        return result
    }
    private func info(_ id: UUID, _ obj: AnyObject) -> PhysicalDeviceInfo {
        let parts = unsafeBitCast(obj, to: PhysicalDeviceShim.self).describe().components(separatedBy: " (")
        let f = parts.dropFirst().joined(separator: " (").trimmingCharacters(in: CharacterSet(charactersIn: ")")).components(separatedBy: ", ")
        return PhysicalDeviceInfo(identifier: id, name: parts.first ?? "", model: nil, osVersion: f.count > 1 ? f[1] : nil,
                                  transport: nil, connectionState: f.first, pairingState: nil)
    }
    func listDevices() throws -> [PhysicalDeviceInfo] { try checkedManager().devices().map { info($0.key, $0.value) } }
    func openHID(identifier: UUID) async throws -> PhysicalHIDLink { try await openFeature(identifier: identifier, feature: PhysicalFeature.hid) }
    func openFeature(identifier: UUID, feature: String) async throws -> PhysicalHIDLink {
        guard let obj = try checkedManager().devices()[identifier] else { throw PhysicalDeviceError.noSuchDevice(identifier.uuidString) }
        let state = info(identifier, obj).connectionState
        guard state == "Connected" else { throw PhysicalDeviceError.unavailable(state ?? "unknown state") }
        let res: PhysicalPeerExistential
        do { res = try await unsafeBitCast(obj, to: PhysicalDeviceShim.self).connection(feature) }
        catch { throw PhysicalDeviceError.connectionRefused(String(describing: error)) }
        guard let raw = UnsafeRawPointer(bitPattern: res.object) else { throw PhysicalDeviceError.connectionRefused("empty Mercury peer") }
        let peer = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()
        var mirror: Mirror? = Mirror(reflecting: peer)
        while let cur = mirror {
            if let conn = cur.children.first(where: { $0.label == "connection" })?.value as? xpc_object_t {
                return PhysicalHIDLink(peer: peer, connection: conn)
            }
            mirror = cur.superclassMirror
        }
        throw PhysicalDeviceError.connectionRefused("remote connection unavailable in Mercury peer")
    }
}

/// CoreDevice and CoreDeviceUtilities weak imports verified before in-process calls (keep in step with CoreDeviceStubs).
let physicalInProcessSymbols: [String] = {
    let m = ["Ma", "Mn", "N"], c = ["Ma", "Mm", "Mn", "Mo", "N"], h = m + ["SHAAMc", "SQAAMc"], cap = m + ["AA0bE0AAMc", "AA0bE0AAWP"]
    func exp(_ mod: String, _ rows: [(String, [String])]) -> [String] { rows.flatMap { p, s in s.map { mod + p + $0 } } }
    return exp("$s10CoreDevice", [
        ("010AssertableB5StateV", h + ["04coreB14ServicesLoadedACvgZ", "08extendedB10InfoLoadedACvgZ",
            "30developerModeEnabledIfRequiredACvgZ", "50remoteServiceDiscoveryTrustedConnectivityAvailableACvgZ"]),
        ("06RemoteB0C", c + [
            "07acquireB14UsageAssertion10withReason12requirementsAA0beF0CSS_AA0eF12RequirementsVtYaKF",
            "07acquireB14UsageAssertion10withReason12requirementsAA0beF0CSS_AA0eF12RequirementsVtYaKFTu",
            "11descriptionSSvg", "15supportsFeature12identifiedBySbSS_tFTj",
            "13xpcConnection22forFeatureIdentifiedBy7Mercury07XPCPeerE0_pSS_tYaKF",
            "13xpcConnection22forFeatureIdentifiedBy7Mercury07XPCPeerE0_pSS_tYaKFTu",
            "17getImplementation3for12ProtocolTypeQzAA22CapabilityStaticMemberVyxG_tYaKAA0bI0RzlFTjTu"]),
        ("0B14UsageAssertionC", c + ["07releaseD0yyFTj",
            "27registerInvalidationHandler15invokingOnQueue7handlerySo17OS_dispatch_queueCSg_ys5Error_pSgctFTj"]),
        ("0B7ManagerC", c + ["6sharedACvgZ", "7devicesSDy10Foundation4UUIDVAA06RemoteB0CGvgTj"]),
        ("0B10Capability", ["TL"]), ("0B11OrientationO", ["8rawValueSSvg", "Ma"]), ("0aB5ErrorV", ["Ma", "s0C0AAMc"]),
        ("10CapabilityV", h), ("11DisplayInfoV", m + ["11orientationAA011OrientationD0VSgvg", "8displaysSayAA0C0VGvg"]),
        ("15OrientationInfoV", ["07currentbC0AA0bC0Ovg", "07currentb7NonFlatC0AA0bC0Ovg", "Ma", "Mn"]),
        ("17LockStateProtocol", ["Mp", "P07currentcD0AA0cD0VvgTj", "P07currentcD0AA0cD0VvgTjTu"]),
        ("19DisplayInfoProtocol", ["Mp", "P07displayD0AA0cD0VvgTj", "P07displayD0AA0cD0VvgTjTu"]),
        ("19LockStateCapabilityV", cap), ("21DisplayInfoCapabilityV", cap), ("27CaptureScreenshotCapabilityV", cap),
        ("22CapabilityStaticMemberV", ["A2A0bC0RzlE11displayInfoACyAA07DisplaygC0VGvgZ",
            "A2A0bC0RzlE17captureScreenshotACyAA07CapturegC0VGvgZ", "A2A0bC0RzlE9lockStateACyAA04LockgC0VGvgZ", "Mn"]),
        ("25CaptureScreenshotProtocol", ["Mp",
            "P07captureD015displayUniqueID6format0aB9Utilities0cD6OutputVSSSg_AG0D11ImageFormatOtYaAA0aB5ErrorVYKFTj",
            "P07captureD015displayUniqueID6format0aB9Utilities0cD6OutputVSSSg_AG0D11ImageFormatOtYaAA0aB5ErrorVYKFTjTu"]),
        ("26UsageAssertionRequirementsV", m + ["12deviceStates12capabilitiesACShyAA010AssertableB5StateVG_ShyAA10CapabilityVGtcfC"]),
        ("7DisplayV", ["10nativeSizeSo6CGSizeVvg", "10pointScaleSivg", "18currentOrientationSSvg", "7primarySbvg", "Ma", "Mn"]),
        ("9LockStateV", m + ["18isPasscodeRequiredSbvg"]),
    ]) + exp("$s19CoreDeviceUtilities", [
        ("21ScreenshotImageFormatO", h + ["3pngyA2CmFWC", "SYAAMc", "s12CaseIterableAAMc"]),
        ("23CaptureScreenshotOutputV", m + ["5imageSo10CGImageRefavg"]),
    ]) + ["$s12ProtocolType10CoreDevice0D10CapabilityPTl"]
}()
