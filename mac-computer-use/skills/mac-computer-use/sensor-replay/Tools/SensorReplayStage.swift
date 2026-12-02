import Foundation

private func requireStage(_ ok: Bool, _ msg: String) throws { if !ok { throw SensorReplay.InvalidFixture(msg) } }

func sensorReplayFixtureBytes(_ path: String) throws -> Data {
    try requireStage(path.hasPrefix("/"), "Give an absolute fixture file path.")
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? h.close() }
    var info = stat()
    try requireStage(fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size <= SensorReplay.byteLimit,
                     "Expected a regular fixture file up to 16 MiB.")
    let data = try h.read(upToCount: SensorReplay.byteLimit + 1) ?? Data()
    try requireStage(data.count == info.st_size, "Fixture changed during read.")
    return data
}

func sensorReplayXCRun(_ runner: SimulatorPreparationTask, _ step: String, _ args: [String], timeout: TimeInterval) throws -> String {
    do { return try runner.run("/usr/bin/xcrun", args, timeout: timeout, stream: false) }
    catch let err as SimulatorPreparationError {
        let detail = err.standardError.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.last(where: { !$0.isEmpty }).map { ": " + $0 } ?? ""
        let reason = err.kind == .timedOut ? " timed out after \(Int(timeout)) s" : err.kind == .cancelled ? " was cancelled" : " failed" + detail
        throw SensorReplay.InvalidFixture(step + reason + ".")
    }
}

func stageSensorReplayCommand(
    _ arguments: [String], runner: SimulatorPreparationTask,
    runXC: (SimulatorPreparationTask, String, [String], TimeInterval) throws -> String = sensorReplayXCRun
) throws -> [String: Any] {
    func checkNotCancelled(_ step: String) throws { try requireStage(!runner.isCancelled, step + " was cancelled.") }
    guard arguments.count == 4, ["simulator", "device"].contains(arguments[0]),
          let device = UUID(uuidString: arguments[1]),
          arguments[2].range(of: #"^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil else {
        throw SensorReplay.InvalidFixture("Usage: macpilot-sensor-replay simulator|device UUID BUNDLE_ID ABSOLUTE_FIXTURE.json")
    }
    try checkNotCancelled("Staging")
    let app = arguments[2], data = try sensorReplayFixtureBytes(arguments[3]), replay = try SensorReplay(data: data)
    try checkNotCancelled("Staging")
    let id = UUID(), name = SensorReplay.filename(id: id), relative = "Documents/" + name, fm = FileManager.default
    if arguments[0] == "simulator" {
        let container = try runXC(runner, "simctl get_app_container", ["simctl", "get_app_container", device.uuidString, app, "data"], 20)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try requireStage(container.hasPrefix("/"), "No simulator data container.")
        let docs = URL(fileURLWithPath: container).resolvingSymlinksInPath().appendingPathComponent("Documents")
        var st = stat()
        if lstat(docs.path, &st) == 0 {
            try requireStage((st.st_mode & S_IFMT) == S_IFDIR, "Documents must be inside the selected app container.")
        } else if errno == ENOENT { try fm.createDirectory(at: docs, withIntermediateDirectories: false) }
        try requireStage(docs.resolvingSymlinksInPath().standardizedFileURL.path == docs.standardizedFileURL.path,
                         "Documents must be inside the selected app container.")
        let file = docs.appendingPathComponent(name); var published = false
        defer { if !published { try? fm.removeItem(at: file) } }
        try checkNotCancelled("Simulator write"); try data.write(to: file, options: .withoutOverwriting)
        try requireStage(try sensorReplayFixtureBytes(file.path) == data, "Simulator readback differs.")
        try checkNotCancelled("Simulator ready marker")
        try Data().write(to: file.appendingPathExtension("ready"), options: .withoutOverwriting); published = true
    } else {
        let scratch = fm.temporaryDirectory.appendingPathComponent("macpilot-replay-" + id.uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        let src = scratch.appendingPathComponent(name), readback = scratch.appendingPathComponent("readback.json")
        try data.write(to: src)
        let domain = ["--device", device.uuidString, "--domain-type", "appDataContainer", "--domain-identifier", app, "--timeout", "30"]
        func copy(_ dir: String, _ s: String, _ d: String, step: String) throws {
            _ = try runXC(runner, step, ["devicectl", "device", "copy", dir, "--source", s, "--destination", d] + domain, 45)
        }
        try copy("to", src.path, relative, step: "devicectl copy to")
        try copy("from", relative, readback.path, step: "devicectl copy from")
        try requireStage(try sensorReplayFixtureBytes(readback.path) == data, "Device readback differs.")
        try checkNotCancelled("devicectl ready marker")
        let marker = scratch.appendingPathComponent("ready"); try Data([1]).write(to: marker)
        try copy("to", marker.path, relative + ".ready", step: "devicectl ready marker")
    }
    return ["state": "staged", "id": id.uuidString, "app": app, "events": replay.events.count, "path": relative]
}
