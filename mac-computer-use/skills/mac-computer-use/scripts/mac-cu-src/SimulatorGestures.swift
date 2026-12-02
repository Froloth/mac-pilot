// A complete, validated touch timeline: one call owns its contacts from the first down to the last up.
import Foundation
import CoreGraphics

enum SimulatorGesturePhase: String { case down, move, up }
struct SimulatorGestureTouch { let id: Int, phase: SimulatorGesturePhase, point: CGPoint }
struct SimulatorGestureSample { let time: Double, contacts: [GestureContact] }
struct SimulatorGestureFrame {
    let time: Double, touches: [SimulatorGestureTouch], active: [Int: CGPoint]
    var contacts: [GestureContact] {
        (active.map { GestureContact(id: $0.key, point: $0.value, touching: true) }
            + touches.filter { $0.phase == .up }.map { GestureContact(id: $0.id, point: $0.point, touching: false) }).sorted { $0.id < $1.id }
    }
}

struct SimulatorGestureTimeline {
    static let maximumDuration = 10.0, maximumFrames = 1201
    let frames: [SimulatorGestureFrame], maximumContacts: Int
    var duration: Double { frames.last?.time ?? 0 }

    init(arguments: [String: Any], size: CGSize) throws {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw ToolError("The simulator has no valid screen size for a gesture.")
        }
        guard let input = arguments["frames"] as? [[String: Any]], !input.isEmpty, input.count <= Self.maximumFrames else {
            throw ToolError("gesture needs frames: 1...\(Self.maximumFrames) timestamped touch frames.")
        }
        func number(_ v: Any?) -> Double? {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        var parsed: [SimulatorGestureFrame] = [], active: [Int: CGPoint] = [:], prevTime = -Double.infinity, maxCount = 0
        for (index, item) in input.enumerated() {
            let loc = "gesture frames[\(index)]"
            guard let time = number(item["time"]), time >= 0, time <= Self.maximumDuration, time > prevTime else {
                throw ToolError("\(loc).time must increase strictly, from 0 to \(Int(Self.maximumDuration)) seconds; combine simultaneous changes in one frame.")
            }
            guard let changes = item["touches"] as? [[String: Any]], changes.count <= 3 else {
                throw ToolError("\(loc).touches must contain at most 3 contact changes.")
            }
            var seen: Set<Int> = [], touches: [SimulatorGestureTouch] = []
            for c in changes {
                guard let v = number(c["id"]), v.rounded() == v, (1...3).contains(v) else { throw ToolError("\(loc): each touch id must be an integer from 1 to 3.") }
                let id = Int(v)
                guard seen.insert(id).inserted else { throw ToolError("\(loc): touch id \(id) occurs twice; combine its change into one entry.") }
                guard let name = c["phase"] as? String, let phase = SimulatorGesturePhase(rawValue: name) else { throw ToolError("\(loc): touch \(id) phase must be down, move or up.") }
                guard let x = number(c["x"]), let y = number(c["y"]), x >= 0, y >= 0, x <= size.width, y <= size.height else {
                    throw ToolError("\(loc): touch \(id) needs finite x and y within the \(Int(size.width))×\(Int(size.height)) point screen.")
                }
                let pt = CGPoint(x: x, y: y)
                if phase == .down { guard active[id] == nil else { throw ToolError("\(loc): touch \(id) is already down.") }; active[id] = pt }
                else { guard active[id] != nil else { throw ToolError("\(loc): touch \(id) must go down before \(name).") }; active[id] = phase == .up ? nil : pt }
                touches.append(SimulatorGestureTouch(id: id, phase: phase, point: pt))
            }
            maxCount = max(maxCount, active.count); parsed.append(SimulatorGestureFrame(time: time, touches: touches, active: active)); prevTime = time
        }
        guard maxCount > 0 else { throw ToolError("gesture needs at least one down and up contact.") }
        guard active.isEmpty else { throw ToolError("gesture must end with every contact up; still down: \(active.keys.sorted()).") }
        (frames, maximumContacts) = (parsed, maxCount)
    }

    func samples() -> [SimulatorGestureSample] {
        var result: [SimulatorGestureSample] = [], previous: SimulatorGestureFrame?
        for frame in frames {
            if let before = previous, !before.active.isEmpty {
                let dest = Dictionary(uniqueKeysWithValues: frame.touches.filter { $0.phase != .down }.map { ($0.id, $0.point) })
                if before.active.contains(where: { id, pt in dest[id].map { $0 != pt } ?? false }) {
                    let interval = frame.time - before.time; var tick = 1
                    while Double(tick) / 60 < interval {
                        let elapsed = Double(tick) / 60, f = elapsed / interval
                        let contacts = before.active.map { id, pt -> GestureContact in
                            let to = dest[id] ?? pt
                            return GestureContact(id: id, point: CGPoint(x: pt.x + (to.x - pt.x) * f, y: pt.y + (to.y - pt.y) * f), touching: true)
                        }.sorted { $0.id < $1.id }
                        result.append(SimulatorGestureSample(time: before.time + elapsed, contacts: contacts)); tick += 1
                    }
                }
            }
            result.append(SimulatorGestureSample(time: frame.time, contacts: frame.contacts)); previous = frame
        }
        return result
    }
}

var simulatorGestureLinks: [String: GestureHIDLink] = [:]

func runSimulatorGesture(arguments: [String: Any], device: NSObject, screen: ActiveScreen?, cancelled: () -> Bool) throws -> String {
    let timeline = try SimulatorGestureTimeline(arguments: arguments, size: screen?.points ?? screenSize(of: device))
    guard !cancelled() else { throw ToolError("The gesture was cancelled before it started.") }
    _ = try hidLink(for: device)
    let id = udid(of: device)
    let link = try simulatorGestureLinks[id] ?? { let c = try GestureHIDLink(device: device); simulatorGestureLinks[id] = c; return c }()
    var finished = false
    defer { if !finished { try? link.reset(screen: screen); simulatorGestureLinks[id] = nil } }
    try link.reset(screen: screen)
    let start = ProcessInfo.processInfo.systemUptime
    for sample in timeline.samples() {
        while true {
            guard !cancelled() else { throw ToolError("The gesture was cancelled.") }
            let remaining = start + sample.time - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            Thread.sleep(forTimeInterval: min(remaining, 0.01))
        }
        if !sample.contacts.isEmpty { try link.send(sample.contacts, screen: screen) }
    }
    try link.reset(screen: screen); finished = true
    return "Sent a gesture with up to \(timeline.maximumContacts) \(timeline.maximumContacts == 1 ? "finger" : "fingers") (\(timeline.frames.count) frames, \(String(format: "%.3f", timeline.duration)) seconds)."
}
