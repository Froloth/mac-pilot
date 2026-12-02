import AVFAudio
import CoreLocation
import Foundation
import ImageIO

public struct SensorReplay: Sendable {
    public struct InvalidFixture: Error, LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    public struct Vector: Decodable, Sendable { public let x, y, z: Double }
    public struct Motion: Decodable, Sendable { public let accelerationG, rotationRate: Vector?; public let steps: Int? }
    public struct Workout: Decodable, Sendable { public let heartRateBPM, distanceMeters, activeEnergyKcal, cadenceSPM: Double?; public let phase: String? }
    public struct Location: Decodable, Sendable {
        public let latitude, longitude: Double
        public let altitudeMeters, horizontalAccuracyMeters, verticalAccuracyMeters, speedMPS, courseDegrees: Double?
        public func location(at date: Date) -> CLLocation {
            CLLocation(coordinate: .init(latitude: latitude, longitude: longitude), altitude: altitudeMeters ?? 0,
                       horizontalAccuracy: horizontalAccuracyMeters ?? 0,
                       verticalAccuracy: verticalAccuracyMeters ?? (altitudeMeters == nil ? -1 : 0),
                       course: courseDegrees ?? -1, speed: speedMPS ?? -1, timestamp: date)
        }
    }
    public struct Microphone: Decodable, Sendable {
        public let sampleRate: Int, pcmS16LE: Data
        public func buffer() throws -> AVAudioPCMBuffer {
            let frames = AVAudioFrameCount(pcmS16LE.count / 2)
            guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 1, interleaved: false),
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames),
                  let ch = buf.int16ChannelData else { throw InvalidFixture("Cannot allocate microphone buffer.") }
            buf.frameLength = frames
            _ = pcmS16LE.copyBytes(to: UnsafeMutableRawBufferPointer(start: ch[0], count: pcmS16LE.count))
            return buf
        }
    }
    public struct Camera: Decodable, Sendable {
        public let imageData: Data
        public func image() throws -> CGImage {
            guard let src = CGImageSourceCreateWithData(imageData as CFData, nil),
                  let kind = CGImageSourceGetType(src) as String?, ["public.jpeg", "public.png"].contains(kind),
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
                  (1...8192).contains(w), (1...8192).contains(h), w * h <= 16_777_216,
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw InvalidFixture("Expected a decodable PNG or JPEG frame up to 16 megapixels.")
            }
            return img
        }
    }
    public enum Input: Sendable { case motion(Motion), workout(Workout), location(Location), microphone(Microphone), camera(Camera) }
    public struct Event: Decodable, Sendable {
        public let offsetMs: Int, input: Input
        private enum Key: String, CodingKey, CaseIterable { case offsetMs, motion, workout, location, microphone, camera }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self); offsetMs = try c.decode(Int.self, forKey: .offsetMs)
            let keys = c.allKeys.filter { $0 != .offsetMs }
            guard keys.count == 1, let key = keys.first else { throw InvalidFixture("Expected one sensor per event.") }
            switch key {
            case .motion:
                let v = try c.decode(Motion.self, forKey: key)
                try SensorReplay.require((v.steps != nil || v.accelerationG != nil || v.rotationRate != nil) && (v.steps.map { $0 >= 0 } ?? true), "Invalid motion sample.")
                input = .motion(v)
            case .workout:
                let v = try c.decode(Workout.self, forKey: key)
                let m = [v.heartRateBPM, v.distanceMeters, v.activeEnergyKcal, v.cadenceSPM].compactMap { $0 }
                try SensorReplay.require((!m.isEmpty || v.phase != nil) && m.allSatisfy { $0 >= 0 } && (v.phase.map(["running", "paused", "ended"].contains) ?? true), "Invalid workout sample.")
                input = .workout(v)
            case .location:
                let v = try c.decode(Location.self, forKey: key)
                try SensorReplay.require((-90...90).contains(v.latitude) && (-180...180).contains(v.longitude), "Invalid location coordinates.")
                let nonNeg = [v.horizontalAccuracyMeters, v.verticalAccuracyMeters, v.speedMPS].compactMap { $0 }
                try SensorReplay.require(nonNeg.allSatisfy { $0.isFinite && $0 >= 0 } && (v.altitudeMeters?.isFinite ?? true) && (v.courseDegrees.map { (0..<360).contains($0) } ?? true),
                                         "Location accuracy and speed must be zero or more; course must be 0 to under 360.")
                input = .location(v)
            case .microphone:
                let v = try c.decode(Microphone.self, forKey: key)
                try SensorReplay.require((8000...192000).contains(v.sampleRate) && !v.pcmS16LE.isEmpty && v.pcmS16LE.count.isMultiple(of: 2), "Invalid mono PCM16LE sample.")
                input = .microphone(v)
            case .camera: let v = try c.decode(Camera.self, forKey: key); _ = try v.image(); input = .camera(v)
            case .offsetMs: throw InvalidFixture("Missing sensor payload.")
            }
        }
    }

    public static let byteLimit = 16 * 1024 * 1024
    public let events: [Event]
    private struct Document: Decodable { let version: Int, events: [Event] }
    private static func require(_ ok: Bool, _ msg: String) throws { if !ok { throw InvalidFixture(msg) } }

    public init(data: Data) throws {
        try Self.require(data.count <= Self.byteLimit, "Fixture exceeds 16 MiB.")
        let doc = try JSONDecoder().decode(Document.self, from: data)
        try Self.require(doc.version == 1 && (1...100_000).contains(doc.events.count), "Expected version 1 and 1 to 100000 events.")
        var prev = 0
        for e in doc.events { try Self.require((prev...86_400_000).contains(e.offsetMs), "Offsets must increase or stay equal within one day."); prev = e.offsetMs }
        events = doc.events
    }

    public static func filename(id: UUID) -> String { "MacPilotReplay-\(id.uuidString).json" }
    private static func url(id: UUID, suffix: String = "", in dir: URL? = nil) throws -> URL {
        try (dir ?? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false))
            .appendingPathComponent(filename(id: id) + suffix)
    }
    private static func isMissing(_ err: Error) -> Bool {
        (err as? CocoaError).map { $0.code == .fileNoSuchFile || $0.code == .fileReadNoSuchFile } ?? false
    }
    public static func load(id: UUID) throws -> Self { try load(id: id, in: nil) }
    static func load(id: UUID, in dir: URL?) throws -> Self {
        let file = try url(id: id, in: dir)
        try Self.require((try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= byteLimit, "Fixture exceeds 16 MiB.")
        return try Self(data: Data(contentsOf: file))
    }
    public static func remove(id: UUID) throws { try remove(id: id, in: nil) }
    static func remove(id: UUID, in dir: URL?) throws {
        for s in ["", ".ready", ".claim"] { do { try FileManager.default.removeItem(at: url(id: id, suffix: s, in: dir)) } catch where isMissing(error) {} }
    }
    public static func receiveNext() async throws -> (id: UUID, replay: SensorReplay) { try await receiveNext(in: nil) }
    static func receiveNext(in customDir: URL?) async throws -> (id: UUID, replay: SensorReplay) {
        let fm = FileManager.default
        let dir = try customDir ?? fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        while true {
            try Task.checkCancellation()
            for marker in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = marker.deletingPathExtension().lastPathComponent
                guard marker.pathExtension == "ready", name.hasPrefix("MacPilotReplay-"),
                      let id = UUID(uuidString: String(name.dropFirst("MacPilotReplay-".count).dropLast(5))),
                      marker.lastPathComponent == filename(id: id) + ".ready" else { continue }
                do { try fm.moveItem(at: marker, to: dir.appendingPathComponent(filename(id: id) + ".claim")) } catch where isMissing(error) { continue }
                defer { try? remove(id: id, in: dir) }
                return (id, try load(id: id, in: dir))
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }
    @MainActor public func play(_ consume: (Event) throws -> Void) async throws {
        let clock = ContinuousClock(), start = clock.now
        for e in events { try await clock.sleep(until: start.advanced(by: .milliseconds(e.offsetMs))); try Task.checkCancellation(); try consume(e) }
    }
}
