import Foundation
import CoreGraphics
@_weakLinked import CoreDevice
@_weakLinked import CoreDeviceUtilities

// In-process CoreDevice calls for one allowed physical device (only reached after PhysicalDeviceLink.inProcessCheck passes).

func coreDeviceImagesBound() -> Bool {
    if #_hasSymbol(DeviceManager.self), #_hasSymbol(RemoteDevice.self), #_hasSymbol(CaptureScreenshotCapability.self),
       #_hasSymbol(LockStateCapability.self), #_hasSymbol(DisplayInfoCapability.self), #_hasSymbol(LockState.self),
       #_hasSymbol(DisplayInfo.self), #_hasSymbol(UsageAssertionRequirements.self), #_hasSymbol(AssertableDeviceState.self),
       #_hasSymbol(Capability.self), #_hasSymbol(DeviceUsageAssertion.self),
       #_hasSymbol(CaptureScreenshotOutput.self), #_hasSymbol(ScreenshotImageFormat.self) { return true }
    return false
}
@inline(never) @_optimize(none)
private func runtimeProtocolType<A: DeviceCapability>(_: A.Type) -> Any.Type { A.ProtocolType.self }
func coreDeviceProtocolTypeMismatch() -> String? {
    [("CaptureScreenshotCapability", runtimeProtocolType(CaptureScreenshotCapability.self), (any CaptureScreenshotProtocol).self as Any.Type),
     ("LockStateCapability", runtimeProtocolType(LockStateCapability.self), (any LockStateProtocol).self),
     ("DisplayInfoCapability", runtimeProtocolType(DisplayInfoCapability.self), (any DisplayInfoProtocol).self)]
        .first { $0.1 != $0.2 }.map { "\($0.0).ProtocolType is \($0.1), the stub declares \($0.2)" }
}

enum PhysicalSessionError: Error, CustomStringConvertible, Equatable {
    case inProcessUnavailable(String), notFound, notConnected(String), busy, timedOut(String), failed(String), closed
    var description: String {
        switch self {
        case .inProcessUnavailable(let r): return "In-process CoreDevice is unavailable: \(r)"
        case .notFound: return "CoreDevice does not know this device; connect it and retry."
        case .notConnected(let d): return "Device not connected: \(d)"
        case .busy: return "A screenshot capture is already in progress on the device."
        case .timedOut(let w): return "The device did not answer \(w) in time."
        case .failed(let d): return d
        case .closed: return "The device session has ended."
        }
    }
}

/// A phone lying flat (faceUp/faceDown) keeps the UI in its last upright orientation, which CoreDevice reports separately.
func physicalUIOrientation(_ current: String, nonFlat: String?) -> String {
    ["faceUp", "faceDown"].contains(current) ? nonFlat ?? current : current
}

struct PhysicalDisplayState: Equatable {
    var portraitPoints: CGSize?, portraitPixels: CGSize?, nativePixels: CGSize?
    var watchPointsWithoutOrientation: CGSize?, anyOrientationPoints: CGSize?
    static func primary(pixels: CGSize, scale: CGFloat, rotation: String?, orientation: String?) -> Self {
        guard pixels.width > 0, pixels.height > 0 else { return Self() }
        var s = Self(nativePixels: pixels)
        guard scale.isFinite, scale > 0 else { return s }
        let rot = (rotation == "rot90" || rotation == "rot270") && pixels.height > pixels.width
        s.anyOrientationPoints = CGSize(width: (rot ? pixels.height : pixels.width) / scale, height: (rot ? pixels.width : pixels.height) / scale)
        guard rotation == "rot0", pixels.height > pixels.width else { return s }
        let pts = CGSize(width: pixels.width / scale, height: pixels.height / scale)
        if orientation == "portrait" { (s.portraitPoints, s.portraitPixels) = (pts, pixels) }
        else if orientation == nil { s.watchPointsWithoutOrientation = pts }
        return s
    }
    func points(for d: PhysicalDeviceInfo) -> CGSize? { d.isIPad ? anyOrientationPoints : (portraitPoints ?? (d.isAppleWatch ? watchPointsWithoutOrientation : nil)) }
}

protocol PhysicalRemote: AnyObject {
    func supports(_ feature: String) -> Bool
    func acquireAssertion(reason: String) async throws -> PhysicalAssertion
    func screenshotCapturer() async throws -> () async throws -> CGImage
    func lockReader() async throws -> () async throws -> Bool
    func displayReader() async throws -> () async throws -> PhysicalDisplayState
}
protocol PhysicalAssertion: AnyObject { func release(); func onInvalidated(_ body: @escaping (String) -> Void) }
protocol PhysicalDevicePort: AnyObject { func remote(_ id: UUID) -> PhysicalRemote? }

enum PhysicalFeature {
    static let screenshot = "com.apple.coredevice.feature.capturescreenshot"
    static let lockState = "com.apple.coredevice.feature.getlockstate"
    static let displayInfo = "com.apple.coredevice.feature.getdisplayinfo"
    static let hid = "com.apple.coredevice.feature.remote.hid.digitizer"
    static let button = "com.apple.coredevice.feature.remote.hid.button"
}

func physicalDeadline<T>(_ seconds: Double, _ what: String, _ body: @escaping () async throws -> T) async throws -> T {
    let once = PhysicalOnce()
    return try await withCheckedThrowingContinuation { cont in
        let work = Task {
            do { let v = try await body(); if once.claim() { cont.resume(returning: v) } }
            catch { if once.claim() { cont.resume(throwing: error) } }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            if once.claim() { work.cancel(); cont.resume(throwing: PhysicalSessionError.timedOut(what)) }
        }
    }
}
func physicalBlocking<T>(_ seconds: Double, _ what: String, _ body: @escaping () async throws -> T) throws -> T {
    let done = DispatchSemaphore(value: 0), box = PhysicalBox<Result<T, Error>>()
    Task { do { box.value = .success(try await physicalDeadline(seconds, what, body)) } catch { box.value = .failure(error) }; done.signal() }
    guard done.wait(timeout: .now() + seconds + 2) == .success, let res = box.value else { throw PhysicalSessionError.timedOut(what) }
    return try res.get()
}
final class PhysicalOnce: @unchecked Sendable {
    private let lock = NSLock(); private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
final class PhysicalBox<T>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: T?
    var value: T? { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

// MARK: - Session and registry

final class PhysicalDeviceSession {
    let id: UUID
    private let port: PhysicalDevicePort, transport: () -> String?, clock: () -> TimeInterval
    var appearWait: TimeInterval = 3, featureWait: TimeInterval = 10, assertionWait: TimeInterval = 30, callWait: TimeInterval = 8
    private let lock = NSLock()
    private var assertion: PhysicalAssertion?, acquiring: Task<Void, Error>?
    private var impls: [String: Any] = [:], fetching: [String: Task<Any, Error>] = [:], isClosed = false
    private(set) var invalidations = 0
    init(id: UUID, port: PhysicalDevicePort, transport: @escaping () -> String?, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        (self.id, self.port, self.transport, self.clock) = (id, port, transport, clock)
    }
    var closed: Bool { lock.withLock { isClosed } }
    var holdsAssertion: Bool { lock.withLock { assertion != nil } }
    var holdsImplementations: Bool { lock.withLock { !impls.isEmpty } }

    private func waitUntil(_ limit: TimeInterval, stepMs: UInt64, _ ready: () -> Bool) async throws -> Bool {
        let end = clock() + limit
        while !ready() { guard clock() < end else { return false }; try await Task.sleep(nanoseconds: stepMs * 1_000_000) }
        return true
    }
    func prepared(for feature: String) async throws -> PhysicalRemote {
        guard !closed else { throw PhysicalSessionError.closed }
        var remote: PhysicalRemote?
        _ = try await waitUntil(appearWait, stepMs: 100) { remote = port.remote(id); return remote != nil }
        guard let remote else { throw PhysicalSessionError.notFound }
        if (transport() != "wired" || !remote.supports(feature)) && !holdsAssertion { try await acquireAssertion(remote) }
        guard try await waitUntil(featureWait, stepMs: 250, { remote.supports(feature) }) else {
            throw PhysicalSessionError.notConnected("the device does not offer \(feature.split(separator: ".").last ?? "") yet; unlock it and keep it on the same network or connected by cable, then retry")
        }
        guard !closed else { throw PhysicalSessionError.closed }
        return remote
    }
    private func acquireAssertion(_ remote: PhysicalRemote) async throws {
        let task: Task<Void, Error> = lock.withLock {
            if let acquiring { return acquiring }
            let made = Task { [weak self] in
                guard let self else { return }
                let held = try await physicalDeadline(self.assertionWait, "the tunnel request (usage assertion)") { try await remote.acquireAssertion(reason: "mac-cu device session") }
                guard self.lock.withLock({ guard !self.isClosed else { return false }; self.assertion = held; return true }) else { held.release(); throw PhysicalSessionError.closed }
                held.onInvalidated { [weak self, weak held] _ in
                    guard let self else { return }
                    self.lock.withLock { if self.assertion === held { self.assertion = nil }; self.invalidations += 1 }
                    self.dropImplementations()
                }
            }
            acquiring = made; return made
        }
        defer { lock.withLock { if acquiring == task { acquiring = nil } } }
        try await task.value
    }
    private func invoke<T>(_ feature: String, _ what: String, fetch: @escaping (PhysicalRemote) async throws -> () async throws -> T) async throws -> T {
        let task: Task<Any, Error> = try lock.withLock {
            if isClosed { throw PhysicalSessionError.closed }
            if let cached = impls[feature] { return Task { cached } }
            if let running = fetching[feature] { return running }
            let made = Task<Any, Error> { [self] in
                let r = try await prepared(for: feature)
                return try await physicalDeadline(callWait, "the implementation request") { try await fetch(r) }
            }
            fetching[feature] = made; return made
        }
        let call: () async throws -> T
        do {
            call = try await task.value as! () async throws -> T
            lock.withLock { if fetching[feature] == task { fetching[feature] = nil; if !isClosed { impls[feature] = call } } }
        } catch { lock.withLock { if fetching[feature] == task { fetching[feature] = nil } }; throw error }
        do { return try await physicalDeadline(callWait, what, call) } catch {
            let busy = (error as? PhysicalSessionError).map { $0 == .busy } ?? ((error as NSError).code == 25003 || String(describing: error).contains("25003"))
            if busy { throw PhysicalSessionError.busy }
            if case PhysicalSessionError.closed = error { throw error }
            dropImplementations()
            throw error is PhysicalSessionError ? error : PhysicalSessionError.failed(String(String(describing: error).prefix(300)))
        }
    }
    func dropImplementations() { lock.withLock { impls.removeAll(); fetching.removeAll() } }
    func capture() async throws -> CGImage { try await invoke(PhysicalFeature.screenshot, "the screenshot request") { try await $0.screenshotCapturer() } }
    func lockState() async throws -> Bool { try await invoke(PhysicalFeature.lockState, "the lock state request") { try await $0.lockReader() } }
    func displayInfo() async throws -> PhysicalDisplayState { try await invoke(PhysicalFeature.displayInfo, "the display request") { try await $0.displayReader() } }
    func close() {
        let held: PhysicalAssertion? = lock.withLock { guard !isClosed else { return nil }; isClosed = true; defer { assertion = nil }; return assertion }
        dropImplementations(); held?.release()
    }
}

final class PhysicalDeviceSessions {
    private let available: () -> InProcessCoreDevice, makePort: () -> PhysicalDevicePort, clock: () -> TimeInterval
    var idleClose: TimeInterval = 120
    private let lock = NSLock()
    private var port: PhysicalDevicePort?, sweeper: DispatchSourceTimer?
    private var entries: [UUID: (session: PhysicalDeviceSession, lastUse: TimeInterval)] = [:], transports: [UUID: String] = [:]
    init(available: @escaping () -> InProcessCoreDevice, makePort: @escaping () -> PhysicalDevicePort, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        (self.available, self.makePort, self.clock) = (available, makePort, clock)
    }
    func noteTransport(_ id: UUID, _ transport: String?) { lock.withLock { transports[id] = transport } }
    var count: Int { lock.withLock { entries.count } }
    var unavailableReason: String? { if case .unavailable(let r) = available() { return r }; return nil }

    func session(_ id: UUID) -> PhysicalDeviceSession? {
        guard case .available = available() else { return nil }
        return lock.withLock {
            let now = clock()
            if let e = entries[id], !e.session.closed { entries[id]?.lastUse = now; return e.session }
            let port = self.port ?? makePort(); self.port = port
            let made = PhysicalDeviceSession(id: id, port: port, transport: { [weak self] in self?.lock.withLock { self?.transports[id] } }, clock: clock)
            entries[id] = (made, now)
            if sweeper == nil {
                let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                t.schedule(deadline: .now() + 30, repeating: 30); t.setEventHandler { [weak self] in self?.sweep() }
                sweeper = t; t.resume()
            }
            return made
        }
    }
    private func remove(where matches: (UUID, TimeInterval) -> Bool) {
        let closing: [PhysicalDeviceSession] = lock.withLock {
            entries.compactMap { matches($0.key, $0.value.lastUse) ? $0.key : nil }.compactMap { entries.removeValue(forKey: $0)?.session }
        }
        closing.forEach { $0.close() }
    }
    func end(_ id: UUID?) { remove { key, _ in id == nil || key == id } }
    func sweep() { let now = clock(); remove { _, lastUse in now - lastUse >= idleClose } }
}

// MARK: - CoreDevice port

final class CoreDevicePort: PhysicalDevicePort {
    func remote(_ id: UUID) -> PhysicalRemote? { DeviceManager.shared.devices[id].map(CoreDeviceRemote.init) }
}
private final class CoreDeviceRemote: PhysicalRemote {
    let device: RemoteDevice
    init(_ device: RemoteDevice) { self.device = device }
    func supports(_ feature: String) -> Bool { device.supportsFeature(identifiedBy: feature) }
    func acquireAssertion(reason: String) async throws -> PhysicalAssertion {
        let req = UsageAssertionRequirements(
            deviceStates: [.developerModeEnabledIfRequired, .coreDeviceServicesLoaded,
                           .extendedDeviceInfoLoaded, .remoteServiceDiscoveryTrustedConnectivityAvailable], capabilities: [])
        return CoreDeviceAssertion(try await device.acquireDeviceUsageAssertion(withReason: reason, requirements: req))
    }
    func screenshotCapturer() async throws -> () async throws -> CGImage {
        let cap = try await device.getImplementation(for: CapabilityStaticMember<CaptureScreenshotCapability>.captureScreenshot)
        return { try await cap.captureScreenshot(displayUniqueID: nil, format: .png).image }
    }
    func lockReader() async throws -> () async throws -> Bool {
        let lock = try await device.getImplementation(for: CapabilityStaticMember<LockStateCapability>.lockState)
        return { try await lock.currentLockState.isPasscodeRequired }
    }
    func displayReader() async throws -> () async throws -> PhysicalDisplayState {
        let disp = try await device.getImplementation(for: CapabilityStaticMember<DisplayInfoCapability>.displayInfo)
        return {
            let info = try await disp.displayInfo
            guard let d = info.displays.first(where: { $0.primary }) else { return PhysicalDisplayState() }
            let o = info.orientation
            return .primary(pixels: d.nativeSize, scale: CGFloat(d.pointScale), rotation: d.currentOrientation,
                            orientation: o.map { physicalUIOrientation($0.currentDeviceOrientation.rawValue, nonFlat: $0.currentDeviceNonFlatOrientation.rawValue) })
        }
    }
}
private final class CoreDeviceAssertion: PhysicalAssertion {
    let assertion: DeviceUsageAssertion
    init(_ assertion: DeviceUsageAssertion) { self.assertion = assertion }
    func release() { assertion.releaseAssertion() }
    func onInvalidated(_ body: @escaping (String) -> Void) {
        let once = PhysicalOnce()
        assertion.registerInvalidationHandler(invokingOnQueue: .global(qos: .utility)) { err in if once.claim() { body(err.map { String(describing: $0) } ?? "invalidated") } }
    }
}
