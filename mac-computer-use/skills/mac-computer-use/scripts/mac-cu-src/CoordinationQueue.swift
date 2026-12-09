// Multi-session resource coordination: exclusive ownership, FIFO usage queues, dead-PID pruning and cooperative notices.
// Pure Foundation only so it runs and unit-tests headlessly without AppKit.
import Foundation

enum CoordinationResource: Hashable {
    case desktopFocus
    case app(String)
    case browser(String)
    case tutor

    var key: String {
        switch self {
        case .desktopFocus: return "desktop_focus"
        case .app(let name): return "app:" + name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        case .browser(let engine): return "browser:" + engine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        case .tutor: return "tutor"
        }
    }

    var label: String {
        switch self {
        case .desktopFocus: return "데스크톱 포커스"
        case .app(let name): return "앱 · \(name)"
        case .browser(let engine): return "브라우저 · \(engine)"
        case .tutor: return "튜터"
        }
    }

    static func == (lhs: CoordinationResource, rhs: CoordinationResource) -> Bool { lhs.key == rhs.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

struct CoordinationHolder: Equatable {
    var sessionID: String
    var label: String
    var agent: String
    var project: String
    var pid: Int32
    var processStart: Double?
    var tool: String
    var acquiredAt: Date
    var purpose: String?

    var json: [String: Any] {
        var o: [String: Any] = [
            "session": sessionID, "label": label, "agent": agent, "project": project,
            "pid": Int(pid), "tool": tool, "acquiredAt": Int(acquiredAt.timeIntervalSince1970),
        ]
        if let purpose, !purpose.isEmpty { o["purpose"] = purpose }
        return o
    }
}

struct CoordinationWaiter: Equatable {
    var ticketID: UUID
    var sessionID: String
    var label: String
    var agent: String
    var project: String
    var pid: Int32
    var processStart: Double?
    var enqueuedAt: Date
    var deadline: Date

    var json: [String: Any] {
        [
            "session": sessionID, "label": label, "agent": agent, "project": project,
            "pid": Int(pid), "enqueuedAt": Int(enqueuedAt.timeIntervalSince1970),
        ]
    }
}

struct CoordinationSnapshot: Equatable {
    var holders: [CoordinationResource: CoordinationHolder]
    var queues: [CoordinationResource: [CoordinationWaiter]]

    var totalWaiters: Int { queues.values.reduce(0) { $0 + $1.count } }
    func waitingCount(for resource: CoordinationResource) -> Int { queues[resource]?.count ?? 0 }
}

enum CoordinationAcquireOutcome: Equatable {
    case acquired(waitedSeconds: Double)
    case timedOut(holder: CoordinationHolder, position: Int)
    case cancelled
}

final class CoordinationCoordinator: @unchecked Sendable {
    private let cond = NSCondition()
    private let isAlive: (Int32, Double?) -> Bool
    private let nowProvider: () -> Date
    private var holders: [CoordinationResource: CoordinationHolder] = [:]
    private var queues: [CoordinationResource: [CoordinationWaiter]] = [:]
    var onChange: (() -> Void)?

    init(isAlive: @escaping (Int32, Double?) -> Bool = isProcessAlive(pid:start:),
         now: @escaping () -> Date = { Date() }) {
        self.isAlive = isAlive
        self.nowProvider = now
    }

    private func pruneLocked(now: Date) -> Bool {
        var changed = false
        for (resource, holder) in holders where !isAlive(holder.pid, holder.processStart) {
            holders.removeValue(forKey: resource)
            changed = true
        }
        for (resource, list) in queues {
            let live = list.filter { $0.deadline > now && isAlive($0.pid, $0.processStart) }
            if live.count != list.count { changed = true }
            if live.isEmpty { queues.removeValue(forKey: resource) } else { queues[resource] = live }
        }
        if changed { cond.broadcast() }
        return changed
    }

    private func removeTicketLocked(_ ticketID: UUID, from resource: CoordinationResource) -> Bool {
        guard var list = queues[resource], let idx = list.firstIndex(where: { $0.ticketID == ticketID }) else { return false }
        list.remove(at: idx)
        if list.isEmpty { queues.removeValue(forKey: resource) } else { queues[resource] = list }
        cond.broadcast()
        return true
    }

    private func currentHolderLocked(for resource: CoordinationResource, excluding ticketID: UUID?) -> CoordinationHolder? {
        if let h = holders[resource] { return h }
        if let first = queues[resource]?.first(where: { $0.ticketID != ticketID }) {
            return CoordinationHolder(sessionID: first.sessionID, label: first.label, agent: first.agent,
                                      project: first.project, pid: first.pid, processStart: first.processStart,
                                      tool: "queued", acquiredAt: first.enqueuedAt, purpose: nil)
        }
        return nil
    }

    /// Acquires exclusive ownership of `resource`, waiting in FIFO order up to `waitSeconds`.
    /// Re-entrant for the same `sessionID` already holding `resource`.
    func acquire(resource: CoordinationResource, holder: CoordinationHolder, waitSeconds: Double,
                 isCancelled: () -> Bool = { false }, onQueuePosition: ((Int) -> Void)? = nil) -> CoordinationAcquireOutcome {
        runWait(resource: resource, holder: holder, takeOwnership: true, waitSeconds: waitSeconds,
                isCancelled: isCancelled, onQueuePosition: onQueuePosition)
    }

    /// Waits in FIFO order until `resource` is not held by another session, without claiming ownership afterward.
    func waitUntilFree(resource: CoordinationResource, waiter: CoordinationHolder, waitSeconds: Double,
                       isCancelled: () -> Bool = { false }, onQueuePosition: ((Int) -> Void)? = nil) -> CoordinationAcquireOutcome {
        runWait(resource: resource, holder: waiter, takeOwnership: false, waitSeconds: waitSeconds,
                isCancelled: isCancelled, onQueuePosition: onQueuePosition)
    }

    private func runWait(resource: CoordinationResource, holder: CoordinationHolder, takeOwnership: Bool,
                         waitSeconds: Double, isCancelled: () -> Bool, onQueuePosition: ((Int) -> Void)?) -> CoordinationAcquireOutcome {
        let clampedWait = waitSeconds.isFinite ? max(0, waitSeconds) : 0
        let started = nowProvider()
        let deadline = started.addingTimeInterval(clampedWait)
        let ticketID = UUID()
        var enqueued = false
        var didWait = false
        var lastReportedPosition = 0
        var shouldNotifyChange = false

        defer {
            if enqueued {
                let removed = cond.withLock { removeTicketLocked(ticketID, from: resource) }
                if removed { onChange?() }
            }
            if lastReportedPosition > 0 { onQueuePosition?(0) }
        }

        while true {
            var posToReport: Int?
            var outcome: CoordinationAcquireOutcome?

            cond.withLock {
                let now = nowProvider()
                if pruneLocked(now: now) { shouldNotifyChange = true }

                if isCancelled() {
                    if enqueued {
                        _ = removeTicketLocked(ticketID, from: resource)
                        enqueued = false
                        shouldNotifyChange = true
                    }
                    outcome = .cancelled
                    return
                }

                if let current = holders[resource] {
                    if current.sessionID == holder.sessionID {
                        if takeOwnership {
                            var updated = holder
                            updated.acquiredAt = current.acquiredAt
                            holders[resource] = updated
                            shouldNotifyChange = true
                        }
                        if enqueued {
                            _ = removeTicketLocked(ticketID, from: resource)
                            enqueued = false
                            shouldNotifyChange = true
                        }
                        outcome = .acquired(waitedSeconds: didWait ? max(0, now.timeIntervalSince(started)) : 0)
                        return
                    }
                } else {
                    let head = queues[resource]?.first
                    if head == nil || head?.ticketID == ticketID {
                        if enqueued {
                            _ = removeTicketLocked(ticketID, from: resource)
                            enqueued = false
                        }
                        if takeOwnership {
                            holders[resource] = holder
                            cond.broadcast()
                        }
                        shouldNotifyChange = true
                        outcome = .acquired(waitedSeconds: didWait ? max(0, now.timeIntervalSince(started)) : 0)
                        return
                    }
                }

                if clampedWait <= 0 || now >= deadline {
                    let pos: Int
                    if let idx = queues[resource]?.firstIndex(where: { $0.ticketID == ticketID }) {
                        pos = idx + 1
                    } else {
                        pos = (queues[resource]?.count ?? 0) + 1
                    }
                    if enqueued {
                        _ = removeTicketLocked(ticketID, from: resource)
                        enqueued = false
                        shouldNotifyChange = true
                    }
                    let current = currentHolderLocked(for: resource, excluding: ticketID) ?? holder
                    outcome = .timedOut(holder: current, position: pos)
                    return
                }

                if !enqueued {
                    let waiter = CoordinationWaiter(
                        ticketID: ticketID, sessionID: holder.sessionID, label: holder.label,
                        agent: holder.agent, project: holder.project, pid: holder.pid,
                        processStart: holder.processStart, enqueuedAt: now,
                        deadline: deadline.addingTimeInterval(2)
                    )
                    queues[resource, default: []].append(waiter)
                    enqueued = true
                    shouldNotifyChange = true
                }
                if let idx = queues[resource]?.firstIndex(where: { $0.ticketID == ticketID }) {
                    let pos = idx + 1
                    if pos != lastReportedPosition {
                        lastReportedPosition = pos
                        posToReport = pos
                    }
                }
            }

            if shouldNotifyChange {
                shouldNotifyChange = false
                onChange?()
            }
            if let posToReport { onQueuePosition?(posToReport) }
            if let outcome { return outcome }

            let nextWake = min(deadline, nowProvider().addingTimeInterval(0.15))
            didWait = true
            cond.withLock {
                if !isCancelled() && nowProvider() < nextWake {
                    _ = cond.wait(until: nextWake)
                }
            }
        }
    }

    @discardableResult
    func release(resource: CoordinationResource, sessionID: String) -> Bool {
        let changed = cond.withLock { () -> Bool in
            guard holders[resource]?.sessionID == sessionID else { return false }
            holders.removeValue(forKey: resource)
            cond.broadcast()
            return true
        }
        if changed { onChange?() }
        return changed
    }

    @discardableResult
    func forceRelease(resource: CoordinationResource) -> CoordinationHolder? {
        let removed = cond.withLock { () -> CoordinationHolder? in
            let prev = holders.removeValue(forKey: resource)
            if prev != nil { cond.broadcast() }
            return prev
        }
        if removed != nil { onChange?() }
        return removed
    }

    func releaseAll(sessionID: String) {
        let changed = cond.withLock { () -> Bool in
            var any = false
            for (resource, holder) in holders where holder.sessionID == sessionID {
                holders.removeValue(forKey: resource)
                any = true
            }
            for (resource, list) in queues {
                let filtered = list.filter { $0.sessionID != sessionID }
                if filtered.count != list.count {
                    any = true
                    if filtered.isEmpty { queues.removeValue(forKey: resource) } else { queues[resource] = filtered }
                }
            }
            if any { cond.broadcast() }
            return any
        }
        if changed { onChange?() }
    }

    func holder(for resource: CoordinationResource) -> CoordinationHolder? {
        let (holder, changed) = cond.withLock { () -> (CoordinationHolder?, Bool) in
            let changed = pruneLocked(now: nowProvider())
            return (holders[resource], changed)
        }
        if changed { onChange?() }
        return holder
    }

    /// Returns waiting sessions for every resource currently held by `sessionID` (excluding `sessionID` itself).
    func waiters(for sessionID: String) -> [(resource: CoordinationResource, waiters: [CoordinationWaiter])] {
        let (result, changed) = cond.withLock { () -> ([(CoordinationResource, [CoordinationWaiter])], Bool) in
            let changed = pruneLocked(now: nowProvider())
            var out: [(CoordinationResource, [CoordinationWaiter])] = []
            for (resource, holder) in holders where holder.sessionID == sessionID {
                let list = (queues[resource] ?? []).filter { $0.sessionID != sessionID }
                if !list.isEmpty { out.append((resource, list)) }
            }
            out.sort { $0.0.key < $1.0.key }
            return (out, changed)
        }
        if changed { onChange?() }
        return result
    }

    func snapshot() -> CoordinationSnapshot {
        let (snap, changed) = cond.withLock { () -> (CoordinationSnapshot, Bool) in
            let changed = pruneLocked(now: nowProvider())
            return (CoordinationSnapshot(holders: holders, queues: queues), changed)
        }
        if changed { onChange?() }
        return snap
    }

    func statusJSON(sessions: [[String: Any]]) -> [String: Any] {
        let snap = snapshot()
        let holderRows = snap.holders.sorted { $0.key.key < $1.key.key }.map { res, h in
            var row = h.json
            row["resource"] = res.key
            row["resourceLabel"] = res.label
            return row
        }
        let queueRows = snap.queues.sorted { $0.key.key < $1.key.key }.map { res, list in
            [
                "resource": res.key,
                "resourceLabel": res.label,
                "waiters": list.enumerated().map { idx, w in
                    var row = w.json
                    row["position"] = idx + 1
                    return row
                },
            ] as [String: Any]
        }
        return [
            "sessions": sessions,
            "holders": holderRows,
            "queues": queueRows,
        ]
    }
}
