import Foundation

let stagingRunner = SimulatorPreparationTask()
signal(SIGTERM, SIG_IGN)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
terminate.setEventHandler { stagingRunner.cancel() }; terminate.resume()
do {
    let result = try stageSensorReplayCommand(Array(CommandLine.arguments.dropFirst()), runner: stagingRunner)
    print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
} catch {
    FileHandle.standardError.write(Data(("Sensor replay: " + error.localizedDescription + "\n").utf8)); exit(1)
}
