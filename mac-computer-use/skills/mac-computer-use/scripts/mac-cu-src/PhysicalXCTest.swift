import CryptoKit
import Darwin
import Foundation
import System
@_weakLinked import CoreDevice
@_weakLinked import CoreDeviceUtilities

private var activePhysicalTest: PhysicalXCTestSession?
private let protectedApprovalAppIDs: Set<String> = [
    "dev.oozoofrog.kcsecretios", "dev.oozoofrog.kcsecretwatch", "com.oozoofrog.ios",
]
private func ensure(_ ok: Bool, _ msg: String) throws { if !ok { throw ToolError(msg) } }

private func xctestSummary(_ payload: [String: Any], action: String) -> String? {
    switch action {
    case "xctestDescribe":
        guard let rows = payload.dicts("elements") else { return nil }
        var lines = ["XCTest: \(rows.count) elements\(payload.bool("truncated") == true ? " (truncated)" : "")."]
        for row in rows {
            let indent = String(repeating: "  ", count: min(32, max(0, row.int("depth") ?? 0)))
            var fields = ["\(row["type"] ?? "?")"]
            if let label = row.str("label"), !label.isEmpty { fields.append(String(reflecting: label)) }
            if let id = row.str("identifier"), !id.isEmpty { fields.append("id=" + String(reflecting: id)) }
            if let value = row.str("value") { fields.append("value=" + String(reflecting: value)) }
            if row.bool("enabled") == false { fields.append("disabled") }
            lines.append(indent + fields.joined(separator: " "))
        }
        return lines.joined(separator: "\n")
    case "xctestStatus": return payload.str("state").map { "XCTest: \($0)." }
    case "xctestWait": return payload.bool("found").map { $0 ? "Found." : "No match." }
    default: return nil
    }
}

@discardableResult
func endPhysicalXCTest(owner: UUID) -> Bool {
    guard let runner = activePhysicalTest, runner.owner == owner else { return false }
    let clean = runner.stop(); activePhysicalTest = nil; return clean
}

func physicalAgentDeviceTool(_ args: [String: Any]) throws -> [String: Any] {
    let action = args.str("action") ?? "", id = args.str("device").flatMap(UUID.init(uuidString:))
    guard let client = currentSession else { throw ToolError("A physical device operation requires an MCP connection.") }
    guard PhysicalXCTestSession.actions.contains(action) else {
        if let runner = activePhysicalTest, action == "release" || (action == "allow" && id != runner.device) {
            try ensure(runner.owner == client.activityID, "Another connection owns the XCTest session.")
            try ensure(action == "release", "Stop the active XCTest session before selecting a different device.")
            endPhysicalXCTest(owner: client.activityID)
        }
        let res = try deviceTool(args)
        if action == "allow" || action == "release" { client.physicalTestAllowed = action == "allow" ? id : nil }
        return res
    }
    guard let id, client.physicalTestAllowed == id else { throw ToolError("Use device allow with this UUID in this MCP connection first.") }
    func reply(_ payload: [String: Any]) throws -> [String: Any] {
        let text = try xctestSummary(payload, action: action) ?? String(decoding: JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        var out = textResult(text)
        out["structuredContent"] = payload; return out
    }
    if action == "xctestStart" {
        try ensure(activePhysicalTest == nil, "A MacPilot XCTest session already exists. Its owner must stop it first.")
        let target = args.str("app")
        if args["app"] != nil {
            try ensure(target.map { $0.utf8.count <= 255 && $0.range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil } ?? false, "app must be a bundle identifier.")
        }
        if let target, protectedApprovalAppIDs.contains(target.lowercased()) {
            throw ToolError("Approval app “\(target)” is strictly local-only and cannot be automated by device XCTest.")
        }
        let selected = try physicalDeviceTool.checkXCTestAccess(id)
        let runner = try PhysicalXCTestSession(owner: client.activityID, selection: selected, target: target)
        (activePhysicalTest, client.physicalTestEnd) = (runner, nil)
        runner.scheduleReaping { [weak client] reason in
            guard activePhysicalTest === runner else { return }
            client?.physicalTestEnd = (id, reason); endPhysicalXCTest(owner: runner.owner)
        }
        return try reply(["state": "starting"])
    }
    guard let runner = activePhysicalTest, runner.device == id, runner.owner == client.activityID else {
        if action == "xctestStatus", let ended = client.physicalTestEnd, ended.device == id { throw ToolError(ended.reason) }
        throw ToolError("No XCTest session owned by this connection on this device.")
    }
    if action == "xctestStop" { return try reply(["state": "stopped", "confirmedRunnerExit": endPhysicalXCTest(owner: client.activityID)]) }
    if action == "xctestStatus" { return try reply(try runner.status()) }
    try physicalDeviceTool.checkXCTestAccess(id)
    let op = String(action.dropFirst("xctest".count)).lowercased()
    if ["wait", "tap", "type"].contains(op) {
        let t = (args["target"] ?? args["label"]) as? String
        try ensure((args["target"] == nil) != (args["label"] == nil) && (t.map { !$0.isEmpty && $0.utf8.count <= 256 } ?? false),
                   "Pass either target (exact identifier) or label (exact label), up to 256 UTF-8 bytes.")
    }
    if op == "type" { try ensure(args.str("text").map { !$0.isEmpty && $0.count <= 200 && $0.utf8.count <= 2048 } ?? false, "Pass 1 to 200 characters, up to 2048 UTF-8 bytes.") }
    return try reply(try runner.command(op, args: args, cancelled: { client.requestCancelled }))
}

// MARK: - Runner session

final class PhysicalXCTestSession {
    static let actions: Set<String> = ["xctestStart", "xctestStatus", "xctestPing", "xctestDescribe", "xctestTap", "xctestType", "xctestActivate", "xctestWait", "xctestStop"]
    private static let exitLock = NSLock()
    private static weak var ownedProcess: Process?
    let owner, device: UUID
    private let session = UUID(), process = Process(), hardwareUDID: String
    private let port = UInt16.random(in: 49152...65535), key = SymmetricKey(size: .bits256)
    private let startupLimit: Double, started = XCTestSocket.now, configuration, work: URL
    private var connection: FDStream?, watchTransfer: (any TransferFilesProtocol)?
    private var watchBundle = "", watchReadError: String?, ready = false, sequence = 0, finished = false, cleaned = false

    static func daemonWillExit() { exitLock.withLock { if let child = ownedProcess, child.isRunning { child.terminate() } } }

    init(owner: UUID, selection: PhysicalDeviceInfo, target: String?) throws {
        guard let hardwareUDID = selection.hardwareUDID, !hardwareUDID.isEmpty else { throw ToolError("Missing hardware UDID for the selected XCTest destination.") }
        // Without a USB loopback (watch, or iPhone/iPad over the network) commands travel as files in the runner's container.
        let watch = selection.isAppleWatch, files = watch || selection.transport != "wired", fm = FileManager.default
        let ptr = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/mac-cu/\(watch ? "watch-xctest.json" : "physical-xctest.json")")
        guard let data = try? Data(contentsOf: ptr), let prep = try? JSONDecoder().decode([String: String].self, from: data),
              prep["transport"] == (watch ? "watch-files-v1" : "usb-socket-v1"), watch || !files || prep["network"] == "files-v1",
              let configPath = prep["configuration"],
              var config = NSDictionary(contentsOfFile: configPath) as? [String: Any],
              var test = config.dict("MacPilotRunner"), let bundle = test.str("TestHostBundleIdentifier") else {
            throw ToolError("Prepare the selected platform with physical-xctest/prepare.py --platform \(watch ? "watchOS" : "iOS") first.")
        }
        (self.owner, self.device, self.hardwareUDID, startupLimit) = (owner, selection.identifier, hardwareUDID, files ? 240 : 90)
        let base = URL(fileURLWithPath: configPath).deletingLastPathComponent().appendingPathComponent("MacPilot-\(session.uuidString)")
        (configuration, work) = (base.appendingPathExtension("xctestrun"), base)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            if files { watchBundle = bundle; watchTransfer = try openWatchTransfer(device: device) }
            var env = test["EnvironmentVariables"] as? [String: String] ?? [:]
            env.merge(["MACPILOT_SESSION": session.uuidString, "MACPILOT_PORT": "\(port)", "MACPILOT_KEY": key.withUnsafeBytes { Data($0).base64EncodedString() }]) { $1 }
            env["MACPILOT_TARGET"] = target
            if files && !watch { env["MACPILOT_TRANSPORT"] = "files" }
            (test["EnvironmentVariables"], test["SystemAttachmentLifetime"]) = (env, "keepNever")
            config["MacPilotRunner"] = test  // separately: a tuple assignment would store test before these edits
            let bytes = try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0)
            try ensure(fm.createFile(atPath: configuration.path, contents: bytes, attributes: [.posixPermissions: 0o600]), "Cannot write the private XCTest configuration.")
            let logURL = work.appendingPathComponent("xcodebuild.log")
            try ensure(fm.createFile(atPath: logURL.path, contents: nil), "Cannot create the runner log.")
            let log = try FileHandle(forWritingTo: logURL); defer { try? log.close() }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
            process.arguments = [
                "test-without-building", "-xctestrun", configuration.path, "-destination", "id=\(hardwareUDID)",
                "-parallel-testing-enabled", "NO", "-destination-timeout", files ? "120" : "30",
                "-test-timeouts-enabled", "YES", "-maximum-test-execution-time-allowance", "960",
                "-resultBundlePath", work.appendingPathComponent("test.xcresult").path
            ]
            (process.standardOutput, process.standardError, process.standardInput) = (log, log, FileHandle.nullDevice)
            try process.run(); Self.exitLock.withLock { Self.ownedProcess = process }
        } catch { try? fm.removeItem(at: work); try? fm.removeItem(at: configuration); throw error }
    }

    func scheduleReaping(_ cleanup: @escaping (String) -> Void) {
        handleQueue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, !self.cleaned else { return }
            let age = XCTestSocket.now - self.started
            if !self.process.isRunning { cleanup(self.exitDescription) }
            else if (!self.ready && age > self.startupLimit) || age > 960 { cleanup(self.ready ? "XCTest session lifetime expired." : self.startupError) }
            else { self.scheduleReaping(cleanup) }
        }
    }
    private var startupError: String { "XCTest did not report ready within \(Int(startupLimit)) seconds." + (watchReadError.map { " " + $0 } ?? "") }
    private var exitDescription: String {
        let exit = "XCTest session ended (xcodebuild exit \(process.terminationStatus))."
        guard process.terminationStatus != 0, let log = try? FileHandle(forReadingFrom: work.appendingPathComponent("xcodebuild.log")) else { return exit }
        defer { try? log.close() }
        guard let len = try? log.seekToEnd(), (try? log.seek(toOffset: len - min(len, 8192))) != nil, let bytes = try? log.readToEnd() else { return exit }
        let tail = String(decoding: bytes, as: UTF8.self), lines = tail.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        // Prefer the runner's own test failure over later Xcode diagnostics-collection noise.
        let detail = (lines.last { $0.contains(": error: -[") } ?? lines.last { $0.localizedCaseInsensitiveContains("error:") } ?? lines.last).map { exit + " " + $0.suffix(400) } ?? exit
        guard tail.localizedCaseInsensitiveContains("enabling automation mode") else { return detail }
        return detail + " Approve the 'Enable UI Automation' Touch ID, Face ID or passcode prompt on the device (or enable Settings > Developer > Enable UI Automation), then retry xctestStart."
    }
    private func abort(_ msg: String) -> ToolError { interrupt(); return ToolError(msg) }
    private func checkProcess() throws {
        try ensure(!finished, "The XCTest session is ending. Stop it before sending commands.")
        // exitDescription reads terminationStatus, which raises while xcodebuild still runs; build it only after exit.
        guard process.isRunning else { throw ToolError(exitDescription) }
    }

    func status() throws -> [String: Any] {
        try checkProcess(); if !ready { try handshake() }
        if !ready && XCTestSocket.now - started > startupLimit { throw abort(startupError) }
        return ["state": ready ? "ready" : "starting"]
    }
    private func handshake() throws {
        if watchTransfer != nil {
            do {
                guard let rec = try watchRead(until: XCTestSocket.now + 5) else { return }
                guard try validate(rec).str("state") == "ready" else { throw XCTestSocketError.frame }; ready = true
            } catch { throw abort("Invalid runner handshake over the file service. Stop the session and rebuild the runner with prepare.py.") }
            return
        }
        guard let wired = try Usbmux.devices().first(where: { $0.isUSB && $0.serial.caseInsensitiveCompare(hardwareUDID) == .orderedSame }) else {
            throw abort("The selected USB device disconnected.")
        }
        guard let cand = try Usbmux.connectIfListening(wired, port: port) else { return }
        do {
            guard try validate(XCTestSocket(fd: cand.fd, key: key).receive(.reply, until: XCTestSocket.now + 4)).str("state") == "ready" else { throw XCTestSocketError.frame }
            (connection, ready) = (cand, true)
        } catch { cand.close(); throw abort("The USB runner handshake failed. Rebuild the runner and start a new session.") }
    }
    private func validate(_ data: Data) throws -> [String: Any] {
        guard let row = parseJSONDict(data), row.str("session") == session.uuidString, row.int("sequence") == sequence else { throw XCTestSocketError.frame }
        return row
    }
    private func send(_ action: String, args: [String: Any], until deadline: Double, cancelled: () -> Bool) throws {
        sequence += 1
        var msg: [String: Any] = ["session": session.uuidString, "sequence": sequence, "action": action]
        for f in ["target", "label", "seconds", "text"] { msg[f] = args[f] }
        let data = try JSONSerialization.data(withJSONObject: msg)
        if watchTransfer != nil { try watchSend(data, until: deadline) }
        else if let connection { try XCTestSocket(fd: connection.fd, key: key).send(data, as: .request, until: deadline, cancelled: cancelled) }
        else { throw XCTestSocketError.closed }
    }
    func command(_ action: String, args: [String: Any], cancelled: () -> Bool) throws -> [String: Any] {
        try checkProcess(); try ensure(ready, "Poll xctestStatus until ready.")
        if cancelled() { throw XCTestSocketError.cancelled }
        let deadline = XCTestSocket.now + (watchTransfer == nil ? 20 : 45), result: [String: Any]
        do {
            try send(action, args: args, until: deadline, cancelled: cancelled)
            if watchTransfer != nil {
                while true {
                    if cancelled() { throw XCTestSocketError.cancelled }
                    guard XCTestSocket.now < deadline else { throw XCTestSocketError.timeout }
                    if let data = try watchRead(until: deadline) { result = try validate(data); break }
                    Thread.sleep(forTimeInterval: 0.2)
                }
            } else if let connection {
                result = try validate(XCTestSocket(fd: connection.fd, key: key).receive(.reply, until: deadline, cancelled: cancelled))
            } else { throw XCTestSocketError.closed }
        } catch { throw abort("Unconfirmed XCTest delivery. Do not repeat input. Start a new session. " + error.localizedDescription) }
        if let err = result.str("error") { throw ToolError(err) }
        return result.filter { $0.key != "session" && $0.key != "sequence" }
    }
    func interrupt() { finished = true; connection?.close(); connection = nil; if process.isRunning { process.terminate() } }
    private func waitForExit(_ s: Double) { let end = XCTestSocket.now + s; while process.isRunning && XCTestSocket.now < end { Thread.sleep(forTimeInterval: 0.05) } }
    @discardableResult
    func stop() -> Bool {
        if process.isRunning, ready, !finished {
            try? send("stop", args: [:], until: XCTestSocket.now + (watchTransfer == nil ? 2 : 8), cancelled: { false })
            waitForExit(watchTransfer == nil ? 10 : 30)
        }
        let clean = !process.isRunning && process.terminationReason == .exit && process.terminationStatus == 0
        interrupt(); waitForExit(2); if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit(); cleaned = true
        Self.exitLock.withLock { if Self.ownedProcess === process { Self.ownedProcess = nil } }
        try? FileManager.default.removeItem(at: configuration); try? FileManager.default.removeItem(at: work)
        return clean
    }

    private func watchIO<T>(_ what: String, local: URL, until deadline: Double, remoteName: String,
                            _ body: @escaping (any TransferFilesProtocol, FileServicePath) async throws -> T) throws -> T {
        guard let transfer = watchTransfer else { throw XCTestSocketError.closed }
        let remote = FileServicePath(domain: .appDataContainer(watchBundle, nil),
                                     relativePath: FilePath("Library/Caches/macpilot-\(session.uuidString)/\(remoteName)"), directoryTransferOptions: nil)
        return try physicalBlocking(max(0, deadline - XCTestSocket.now), what) { defer { try? FileManager.default.removeItem(at: local) }; return try await body(transfer, remote) }
    }
    private func watchSend(_ data: Data, until deadline: Double) throws {
        let name = "request-\(sequence)", local = work.appendingPathComponent(name)
        try XCTestSocket.frame(data, as: .request, key: key).write(to: local, options: .atomic)
        _ = try watchIO("the watch runner request", local: local, until: deadline, remoteName: name) { try await $0.send(to: $1, from: [local]).result }
    }
    private func watchRead(until deadline: Double) throws -> Data? {
        let local = work.appendingPathComponent(UUID().uuidString), frame: Data
        do {
            frame = try watchIO("the watch runner reply", local: local, until: deadline, remoteName: "reply-\(sequence)") { t, r in
                _ = try await t.receive(from: r, to: local).result
                let f = try FileHandle(forReadingFrom: local); defer { try? f.close() }
                return try f.read(upToCount: XCTestSocket.Direction.reply.limit + 5) ?? Data()
            }
        } catch { watchReadError = error.localizedDescription; return nil }
        watchReadError = nil
        guard let data = try XCTestSocket.open(frame, as: .reply, key: key) else { throw XCTestSocketError.frame }
        return data
    }
}

private func openWatchTransfer(device: UUID) throws -> any TransferFilesProtocol {
    let linked = UnsafeMutableRawPointer(bitPattern: -2)
    guard watchFileSymbols.allSatisfy({ dlsym(linked, $0) != nil }),
          let desc = dlsym(linked, "$s10CoreDevice21TransferFilesProtocolMp"), !PhysicalDeviceLink.protocolIsClassBound(desc),
          #_hasSymbol(TransferFilesCapability.self), #_hasSymbol(FileServicePath.self), #_hasSymbol(DeviceFileSystemNode.self),
          #_hasSymbol(FileServicePath.init(domain:relativePath:directoryTransferOptions:)),
          #_hasSymbol(CapabilityStaticMember<TransferFilesCapability>.remoteFileTransfer),
          watchTransferProtocol(TransferFilesCapability.self) == (any TransferFilesProtocol).self else {
        throw ToolError("The selected Xcode does not provide the runner file service.")
    }
    return try physicalBlocking(20, "the runner file service") {
        guard let remote = DeviceManager.shared.devices[device] else { throw PhysicalSessionError.notFound }
        return try await remote.getImplementation(for: CapabilityStaticMember<TransferFilesCapability>.remoteFileTransfer)
    }
}
@inline(never) @_optimize(none)
private func watchTransferProtocol<C: DeviceCapability>(_ c: C.Type) -> Any.Type { C.ProtocolType.self }
private let watchFileSymbols: [String] = [
    "$s10CoreDevice21TransferFilesProtocolMp", "$s10CoreDevice22CapabilityStaticMemberVA2A0bC0RzlE18remoteFileTransferACyAA0h5FilesC0VGvgZ",
    "$s19CoreDeviceUtilities15FileServicePathV0dE6DomainO16appDataContaineryAESS_SSSgtcAEmFWC", "$s19CoreDeviceUtilities15FileServicePathV0dE6DomainOMa",
    "$s19CoreDeviceUtilities15FileServicePathV6domain08relativeF024directoryTransferOptionsA2C0dE6DomainO_6System0dF0VAA0dm9DirectoryjK0VSgtcfC",
] + [
    "$s10CoreDevice17DetailedOperationC6resultxvg",
    "$s10CoreDevice21TransferFilesProtocolP4send2to4fromAA17DetailedOperationCy0aB9Utilities0B14FileSystemNodeVGAI0L11ServicePathV_Say10Foundation3URLVGtYaKFTj",
    "$s10CoreDevice21TransferFilesProtocolP7receive4from2toAA17DetailedOperationCy10Foundation3URLVG0aB9Utilities15FileServicePathV_AKtYaKFTj",
].flatMap { [$0, $0 + "Tu"] } + [
    ("$s10CoreDevice23TransferFilesCapabilityV", ["AA0bE0AAMc", "AA0bE0AAWP", "Ma", "Mn", "N"]),
    ("$s19CoreDeviceUtilities0B14FileSystemNodeV", ["Ma", "Mn", "N"]),
    ("$s19CoreDeviceUtilities15FileServicePathV", ["Ma", "Mn", "N"]),
    ("$s19CoreDeviceUtilities34FileSystemDirectoryTransferOptionsV", ["Ma", "Mn"]),
].flatMap { base, s in s.map { base + $0 } }
