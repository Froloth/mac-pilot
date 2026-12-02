import AppKit

/// Root updates this from authoritative boot/device/presentation evidence. Locks never enter main or the AX executor.
final class SimulatorAXHostLifecycle {
    static let shared = SimulatorAXHostLifecycle()
    private let lock = NSLock()
    private var scopes: [String: SimulatorAXScope] = [:], captures: [String: SimulatorAXScope] = [:], budgets: [String: SimulatorAXBudget] = [:]
    func update(deviceID: String, bootIdentity: String?, presentation: String, generation: UInt64, runtime: String?, qualifiedAXPDisplay: UInt32? = nil) {
        let ok = [deviceID, bootIdentity ?? "", presentation, runtime ?? ""].allSatisfy { !$0.isEmpty }
        transition(deviceID, scope: .some(ok ? SimulatorAXScope(deviceID: deviceID, deviceLifetime: bootIdentity!, presentation: presentation, generation: generation, runtime: runtime!, qualifiedAXPDisplay: qualifiedAXPDisplay) : nil))
    }
    func invalidate(deviceID: String) { transition(deviceID, scope: .some(nil)) }
    func cancelPendingReads(deviceID: String) { transition(deviceID) }
    func begin(deviceID: String, budget: SimulatorAXBudget, revokingCaptures: Bool = false) { transition(deviceID, budget: budget, revokeCaptures: revokingCaptures) }
    func current(deviceID: String) throws -> SimulatorAXScope {
        try lock.withLock {
            guard let s = scopes[deviceID] else { throw ToolError("AX device boot/runtime/presentation identity unavailable; refresh requires authoritative lifecycle update") }
            return s
        }
    }
    func retainRouting(_ snapshot: SimulatorAXSnapshot, budget: SimulatorAXBudget? = nil) throws {
        try lock.withLock {
            guard scopes[snapshot.scope.deviceID] == snapshot.scope, budget?.cancelled != true, budget?.expired != true else {
                revoke([snapshot.captureID]); throw SimulatorAXFailure.targetChanged
            }
            _ = takeCaptures(snapshot.scope.deviceID); captures[snapshot.captureID] = snapshot.scope
        }
    }
    func scopeForCapture(_ captureID: String) throws -> SimulatorAXScope {
        try lock.withLock { guard let s = captures[captureID] else { throw SimulatorAXFailure.staleCapture }; return s }
    }
    private func transition(_ id: String, scope: SimulatorAXScope?? = nil, budget: SimulatorAXBudget? = nil, revokeCaptures: Bool = true) {
        let revoked: [String] = lock.withLock {
            budgets.removeValue(forKey: id)?.cancel(); if let budget { budgets[id] = budget }; if let scope { scopes[id] = scope }
            return revokeCaptures ? takeCaptures(id) : []
        }
        revoke(revoked)
    }
    private func takeCaptures(_ deviceID: String) -> [String] {
        let ids = captures.filter { $0.value.deviceID == deviceID }.map(\.key); ids.forEach { captures.removeValue(forKey: $0) }; return ids
    }
    private func revoke(_ ids: [String]) { if !ids.isEmpty { SimulatorAXExecutor.queue.async { ids.forEach(simulatorAXInvalidate) } } }
}

func simulatorAXHostSnapshot(_ device: NSObject, deviceID: String, screen: ActiveScreen?) throws -> [String: Any] {
    guard !Thread.isMainThread else { throw ToolError("AX reads require background command dispatch") }
    let store = SimulatorAXHostLifecycle.shared, budget = SimulatorAXBudget()
    store.begin(deviceID: deviceID, budget: budget, revokingCaptures: true)
    let snap = try simulatorAXSnapshot(device, screen: screen, scope: try store.current(deviceID: deviceID), currentScope: { try store.current(deviceID: deviceID) }, budget: budget)
    try store.retainRouting(snap, budget: budget); return snap.dictionary
}

func simulatorAXHostAction(_ wire: [String: Any], deviceID: String) throws -> [String: Any] {
    guard !Thread.isMainThread else { throw ToolError("AX actions require background command dispatch") }
    let env = try SimulatorAXEnvelope(wire), store = SimulatorAXHostLifecycle.shared, scope = try store.current(deviceID: deviceID)
    do { guard try store.scopeForCapture(env.captureID) == scope else { return ["state": "targetChanged", "delivery": "notEntered"] } }
    catch SimulatorAXFailure.staleCapture { return ["state": "staleCapture", "delivery": "notEntered"] }
    let op: SimulatorAXOperation = switch env.operation {
    case "press": .press; case "increment": .increment; case "decrement": .decrement
    case "custom": .customAction(env.handle!); case "restore": .restore(receipt: env.handle!)
    case "setValue": .setValue(expected: env.expected!, new: env.value!)
    default: throw SimulatorAXWireError.invalidEnvelope
    }
    let budget = SimulatorAXBudget(); store.begin(deviceID: deviceID, budget: budget)
    return try simulatorAXAction(SimulatorAXActionRequest(captureID: env.captureID, nodeID: env.nodeID, operation: op), budget: budget).dictionary
}
