import Foundation

@main struct CoordinationSelfcheck {
    static var failures = 0
    static var checks = 0

    static func check(_ ok: Bool, _ label: String, line: UInt = #line) {
        checks += 1
        if !ok {
            failures += 1
            print("FAIL \(label) (line \(line))")
        }
    }

    static func main() throws {
        // 1. AgentIdentity detection across Claude Code, Codex, Antigravity, Paseo and Orca + liveness
        let me = ProcessInfo.processInfo.processIdentifier
        let start = processStartTime(of: me)
        check(start != nil && isProcessAlive(pid: me, start: start), "current process start time and liveness")
        check(!isProcessAlive(pid: me, start: (start ?? 100) + 10.0), "PID reuse guard rejects mismatched start time")
        check(!isProcessAlive(pid: 999_999, start: nil), "non-existent PID is dead")

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-cu-id-\(UUID().uuidString)")
        let repoA = tmp.appendingPathComponent("mac-pilot")
        let repoB = tmp.appendingPathComponent("GestureHub")
        try FileManager.default.createDirectory(at: repoA.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let claudeID = AgentIdentity.detect(
            environment: ["CLAUDECODE": "1", "CLAUDE_CODE_HOST_SESSION_ID": "claude-1", "CLAUDE_PROJECT_DIR": repoA.path],
            directory: "/", parent: me
        )
        check(claudeID.agent == "Claude Code" && claudeID.session == "claude-1" && claudeID.project == "mac-pilot" && claudeID.label == "Claude Code · mac-pilot",
              "Claude Code identity & project")

        let codexID = AgentIdentity.detect(
            environment: ["CODEX_SESSION_ID": "codex-2"],
            directory: repoB.path, parent: me
        )
        check(codexID.agent == "Codex" && codexID.session == "codex-2" && codexID.project == "GestureHub",
              "Codex identity & cwd project")

        let agyID = AgentIdentity.detect(
            environment: ["ANTIGRAVITY_SESSION_ID": "agy-3"],
            directory: repoA.path, parent: me
        )
        check(agyID.agent == "Antigravity" && agyID.session == "agy-3" && agyID.project == "mac-pilot",
              "Antigravity identity")

        let paseoID = AgentIdentity.detect(
            environment: ["CLAUDECODE": "1", "PASEO_AGENT_ID": "paseo-4", "PASEO_AGENT_CWD": repoB.path],
            directory: "/", parent: me
        )
        check(paseoID.agent == "Claude Code via Paseo" && paseoID.session == "paseo-4" && paseoID.project == "GestureHub",
              "Paseo wrapped agent identity & project")

        let orcaID = AgentIdentity.detect(
            environment: ["ORCA_AGENT_ID": "orca-5", "ORCA_WORKTREE": repoB.path],
            directory: "/", parent: me
        )
        check(orcaID.agent == "Orca" && orcaID.session == "orca-5" && orcaID.project == "GestureHub",
              "Orca identity & worktree project")

        let roundTripped = AgentIdentity(json: claudeID.json)
        check(roundTripped == claudeID, "AgentIdentity JSON round-trip preserves processStart")

        // 2. FIFO order across 3 competing sessions + cooperative waiter notice + cross-app parallelism
        let lock = NSLock()
        var alivePIDs: Set<Int32> = [101, 102, 103, 104]
        let coord = CoordinationCoordinator(isAlive: { pid, _ in lock.withLock { alivePIDs.contains(pid) } })

        func holder(_ sid: String, _ agent: String, _ project: String, _ pid: Int32, _ tool: String = "act") -> CoordinationHolder {
            CoordinationHolder(sessionID: sid, label: "\(agent) · \(project)", agent: agent, project: project,
                               pid: pid, processStart: nil, tool: tool, acquiredAt: Date(), purpose: "test")
        }

        let h1 = holder("s1", "Claude Code", "mac-pilot", 101)
        let h2 = holder("s2", "Codex", "GestureHub", 102)
        let h3 = holder("s3", "Antigravity", "mac-pilot", 103)

        // Cross-app parallelism + case-normalized resource keys
        check(coord.acquire(resource: .app("Calculator"), holder: h1, waitSeconds: 0) == .acquired(waitedSeconds: 0), "s1 acquires Calculator")
        check(coord.acquire(resource: .app("Notes"), holder: h2, waitSeconds: 0) == .acquired(waitedSeconds: 0), "s2 acquires Notes in parallel")
        check(coord.acquire(resource: .app("Calculator"), holder: h1, waitSeconds: 0) == .acquired(waitedSeconds: 0), "re-entrant acquire succeeds")
        if case .timedOut(let current, _) = coord.acquire(resource: .app("calculator"), holder: h2, waitSeconds: 0) {
            check(current.sessionID == "s1", "case-normalized app key conflicts and returns holder")
        } else {
            check(false, "case-normalized app key should conflict")
        }
        _ = coord.release(resource: .app("Calculator"), sessionID: "s1")
        _ = coord.release(resource: .app("Notes"), sessionID: "s2")

        // FIFO queue ordering on desktopFocus
        check(coord.acquire(resource: .desktopFocus, holder: h1, waitSeconds: 0) == .acquired(waitedSeconds: 0), "s1 acquires desktopFocus")
        let orderLock = NSLock()
        var acquiredOrder: [String] = []
        let g = DispatchGroup()
        let q2Ready = DispatchSemaphore(value: 0)
        let q3Ready = DispatchSemaphore(value: 0)

        g.enter()
        DispatchQueue.global().async {
            let outcome = coord.acquire(resource: .desktopFocus, holder: h2, waitSeconds: 5, onQueuePosition: { pos in
                if pos == 1 { q2Ready.signal() }
            })
            check(outcome != .cancelled, "s2 acquires after s1")
            orderLock.withLock { acquiredOrder.append("s2") }
            _ = coord.release(resource: .desktopFocus, sessionID: "s2")
            g.leave()
        }
        check(q2Ready.wait(timeout: .now() + 2) == .success, "s2 entered queue at position 1")

        g.enter()
        DispatchQueue.global().async {
            let outcome = coord.acquire(resource: .desktopFocus, holder: h3, waitSeconds: 5, onQueuePosition: { pos in
                if pos == 2 { q3Ready.signal() }
            })
            check(outcome != .cancelled, "s3 acquires after s2")
            orderLock.withLock { acquiredOrder.append("s3") }
            _ = coord.release(resource: .desktopFocus, sessionID: "s3")
            g.leave()
        }
        check(q3Ready.wait(timeout: .now() + 2) == .success, "s3 entered queue at position 2")

        let waitingForS1 = coord.waiters(for: "s1")
        check(waitingForS1.count == 1 && waitingForS1[0].waiters.map(\.sessionID) == ["s2", "s3"],
              "waiters(for:) returns FIFO waiters for s1")
        let status = coord.statusJSON(sessions: [["label": h1.label, "pid": 101]])
        check((status["holders"] as? [[String: Any]])?.count == 1 && (status["queues"] as? [[String: Any]])?.count == 1,
              "statusJSON captures holder and queue")

        _ = coord.release(resource: .desktopFocus, sessionID: "s1")
        check(g.wait(timeout: .now() + 5) == .success, "waiters completed")
        check(acquiredOrder == ["s2", "s3"], "FIFO order preserved: \(acquiredOrder)")

        // 3. Cancellation mid-wait removes ticket cleanly
        check(coord.acquire(resource: .tutor, holder: h1, waitSeconds: 0) == .acquired(waitedSeconds: 0), "s1 holds tutor")
        let cancelFlagLock = NSLock()
        var cancelWait = false
        let cancelQueued = DispatchSemaphore(value: 0)
        var cancelOutcome: CoordinationAcquireOutcome?
        let cg = DispatchGroup()
        cg.enter()
        DispatchQueue.global().async {
            cancelOutcome = coord.acquire(resource: .tutor, holder: h2, waitSeconds: 5,
                                          isCancelled: { cancelFlagLock.withLock { cancelWait } },
                                          onQueuePosition: { if $0 == 1 { cancelQueued.signal() } })
            cg.leave()
        }
        check(cancelQueued.wait(timeout: .now() + 2) == .success, "cancelled waiter enqueued")
        cancelFlagLock.withLock { cancelWait = true }
        check(cg.wait(timeout: .now() + 2) == .success, "cancelled waiter returned promptly")
        check(cancelOutcome == .cancelled && coord.snapshot().waitingCount(for: .tutor) == 0, "cancelled outcome and ticket removed")

        // 4. Dead-PID holder auto-eviction
        check(coord.acquire(resource: .tutor, holder: h1, waitSeconds: 0) == .acquired(waitedSeconds: 0), "s1 still holds tutor")
        let deadGroup = DispatchGroup()
        var deadAcquireOK = false
        deadGroup.enter()
        DispatchQueue.global().async {
            if case .acquired = coord.acquire(resource: .tutor, holder: h3, waitSeconds: 5) { deadAcquireOK = true }
            deadGroup.leave()
        }
        usleep(120_000)
        lock.withLock { _ = alivePIDs.remove(101) }
        check(deadGroup.wait(timeout: .now() + 3) == .success && deadAcquireOK, "dead holder auto-evicted so s3 acquires")
        _ = coord.release(resource: .tutor, sessionID: "s3")

        // 5. waitUntilFree waits without claiming ownership afterward
        let h4 = holder("s4", "Codex", "mac-pilot", 104)
        check(coord.acquire(resource: .desktopFocus, holder: h2, waitSeconds: 0) == .acquired(waitedSeconds: 0), "s2 holds desktopFocus")
        let wg = DispatchGroup()
        var waitFreeOK = false
        wg.enter()
        DispatchQueue.global().async {
            if case .acquired = coord.waitUntilFree(resource: .desktopFocus, waiter: h4, waitSeconds: 3) { waitFreeOK = true }
            wg.leave()
        }
        usleep(120_000)
        _ = coord.release(resource: .desktopFocus, sessionID: "s2")
        check(wg.wait(timeout: .now() + 3) == .success && waitFreeOK, "waitUntilFree woke cleanly")
        check(coord.holder(for: .desktopFocus) == nil, "waitUntilFree did not claim ownership")

        print(failures == 0 ? "PASS coordination self-check: \(checks) checks" : "coordination self-check: \(failures) of \(checks) checks failed")
        if failures != 0 { exit(1) }
    }
}
