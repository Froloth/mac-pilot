import Foundation
import CoreGraphics

enum SimulatorOrientation: String, CaseIterable {
    case portrait, landscapeRight = "landscape-right", upsideDown = "upside-down", landscapeLeft = "landscape-left"
    private var index: Int { Self.allCases.firstIndex(of: self)! }
    var clockwise: Self { Self.allCases[(index + 1) % 4] }
    var counterclockwise: Self { Self.allCases[(index + 3) % 4] }
    var picker: String { self == .upsideDown ? "pud" : rawValue }
    var devicectl: String { ["portrait", "landscapeRight", "portraitUpsideDown", "landscapeLeft"][index] }
    var title: String { ["세로", "가로 오른쪽", "거꾸로", "가로 왼쪽"][index] }
    func signedQuarterTurns(to target: Self, direction: String? = nil) -> Int {
        if direction == "clockwise" { return 1 }
        if direction == "counterclockwise" { return -1 }
        let delta = (target.index - index + 4) % 4; return delta == 3 ? -1 : delta
    }
    func screenRotation(inner: Bool) -> String { "rot\(((index + (inner ? 1 : 0)) % 4) * 90)" }
}
func routedSimulatorDisplay(_ integrated: [[String: Any]]) -> [String: Any]? {
    if let active = integrated.first(where: { $0["active"] as? Bool == true }) { return active }
    guard integrated.count == 1, let only = integrated.first, only["active"] == nil,
          only["backlightState"] as? String == "unknown", only["primary"] as? Bool == true else { return nil }
    return only
}
struct SimulatorRotationObservation: Equatable {
    let display, rotation: String, foldable, primary: Bool
    static func read(_ displays: [[String: Any]]) -> Self? {
        let integrated = displays.filter { ($0["type"] as? [String: Any])?["integrated"] != nil }
        guard let active = routedSimulatorDisplay(integrated), let rotation = active["currentOrientation"] as? String,
              ["rot0", "rot90", "rot180", "rot270"].contains(rotation) else { return nil }
        return Self(display: String(describing: active["displayId"] ?? "main"), rotation: rotation,
                    foldable: integrated.count > 1, primary: active["primary"] as? Bool ?? true)
    }
    var inferredOrientation: SimulatorOrientation? {
        guard !(foldable && primary && rotation == "rot0") else { return nil }
        return SimulatorOrientation.allCases.first { $0.screenRotation(inner: foldable && !primary) == rotation }
    }
}
struct SimulatorRotationState {
    private(set) var reference, presentation, pendingGuest: SimulatorOrientation?
    private(set) var lastObservation: SimulatorRotationObservation?
    var nextClockwise: SimulatorOrientation { (reference ?? .portrait).clockwise }
    mutating func observe(_ obs: SimulatorRotationObservation?) {
        guard let obs else { return }
        if pendingGuest == obs.inferredOrientation { pendingGuest = nil }
        if presentation == nil, pendingGuest == nil, obs != lastObservation { reference = obs.inferredOrientation }
        lastObservation = obs
    }
    mutating func deliver(_ orientation: SimulatorOrientation, after obs: SimulatorRotationObservation?,
                          presentsDevice: Bool, send: () throws -> Void) rethrows {
        try send(); sent(orientation, after: obs, presentsDevice: presentsDevice)
    }
    mutating func sent(_ orientation: SimulatorOrientation, after obs: SimulatorRotationObservation?, presentsDevice: Bool = true) {
        (reference, presentation, pendingGuest, lastObservation) = (orientation, presentsDevice ? orientation : nil, presentsDevice ? nil : orientation, obs)
    }
}
func rotationQuarterTurns(_ rotation: String) -> Int { ["rot0", "rot90", "rot180", "rot270"].firstIndex(of: rotation) ?? 0 }
func simulatorRotatedImage(_ image: CGImage, quarterTurns: Int) throws -> CGImage {
    let turns = (quarterTurns % 4 + 4) % 4
    if turns == 0 { return image }
    let (w, h) = (image.width, image.height), size = turns % 2 == 0 ? CGSize(width: w, height: h) : CGSize(width: h, height: w)
    guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw SimulatorImageRotationError.allocation
    }
    ctx.translateBy(x: size.width / 2, y: size.height / 2); ctx.rotate(by: -CGFloat(turns) * .pi / 2)
    ctx.draw(image, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
    guard let result = ctx.makeImage() else { throw SimulatorImageRotationError.allocation }
    return result
}
private enum SimulatorImageRotationError: Error { case allocation }
