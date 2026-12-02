import AppKit

private func touchScale(_ v: CGRect, _ s: CGSize) -> CGFloat? {
    s.width > 0 && s.height > 0 && v.width > 0 && v.height > 0 ? min(v.width / s.width, v.height / s.height) : nil
}
func simulatorTouchPosition(_ point: CGPoint, viewport: CGRect, screen: CGSize) -> CGPoint? {
    guard let s = touchScale(viewport, screen) else { return nil }
    return CGPoint(x: viewport.midX + (point.x - screen.width / 2) * s, y: viewport.midY - (point.y - screen.height / 2) * s)
}
func simulatorScreenPoint(_ point: CGPoint, viewport: CGRect, screen: CGSize, clamp: Bool) -> CGPoint? {
    guard let s = touchScale(viewport, screen) else { return nil }
    let raw = CGPoint(x: screen.width / 2 + (point.x - viewport.midX) / s, y: screen.height / 2 - (point.y - viewport.midY) / s)
    return clamp ? CGPoint(x: min(max(raw.x, 0), screen.width), y: min(max(raw.y, 0), screen.height))
        : (CGRect(origin: .zero, size: screen).contains(raw) ? raw : nil)
}

final class SimulatorTouchOverlay {
    let layer = CALayer()
    private var markers: [Int: CALayer] = [:], positions: [Int: CGPoint] = [:], lifts: [Int: UUID] = [:]
    private var screen = CGSize(width: 1, height: 1)
    init() { layer.zPosition = 10; layer.masksToBounds = true }
    private func pos(_ point: CGPoint) -> CGPoint { simulatorTouchPosition(point, viewport: layer.bounds, screen: screen) ?? .zero }
    func layout(viewport: CGRect, screen: CGSize, backingScale: CGFloat = 2) {
        layer.frame = viewport; self.screen = screen; layer.contentsScale = backingScale
        markers.values.forEach { $0.sublayers?.forEach { $0.contentsScale = backingScale } }
        positions.forEach { markers[$0]?.position = pos($1) }
    }
    func update(_ contacts: [GestureContact]) {
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        let active = Set(contacts.filter(\.touching).map(\.id))
        for c in contacts where c.touching {
            let m = markers[c.id] ?? makeMarker(c.id); markers[c.id] = m; positions[c.id] = c.point; lifts[c.id] = nil
            m.removeAnimation(forKey: "lift"); m.opacity = 1; m.position = pos(c.point)
        }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (id, m) in markers where !active.contains(id) && lifts[id] == nil {
            if let last = contacts.first(where: { $0.id == id }) { positions[id] = last.point; m.position = pos(last.point) }
            let token = UUID(); lifts[id] = token; m.opacity = 0
            if !reduced {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1; fade.toValue = 0; fade.duration = 0.22; m.add(fade, forKey: "lift")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (reduced ? 0 : 0.22)) { [weak self] in
                guard let self, self.lifts[id] == token else { return }
                m.removeFromSuperlayer(); self.markers[id] = nil; self.positions[id] = nil; self.lifts[id] = nil
            }
        }
    }
    func clear() { markers.values.forEach { $0.removeFromSuperlayer() }; markers = [:]; positions = [:]; lifts = [:] }
    private func makeMarker(_ id: Int) -> CALayer {
        let colors: [NSColor] = [.systemBlue, .systemPink, .systemOrange], m = CALayer()
        m.bounds = CGRect(x: 0, y: 0, width: 36, height: 36); m.cornerRadius = 18
        m.backgroundColor = colors[(id - 1) % colors.count].withAlphaComponent(0.65).cgColor
        m.borderColor = NSColor.white.cgColor; m.borderWidth = 2
        m.shadowColor = NSColor.black.cgColor; m.shadowOpacity = 0.45; m.shadowRadius = 3
        let n = CATextLayer(); n.string = "\(id)"; n.font = NSFont.systemFont(ofSize: 17, weight: .bold); n.fontSize = 17
        n.foregroundColor = NSColor.white.cgColor; n.alignmentMode = .center
        n.contentsScale = layer.contentsScale; n.frame = CGRect(x: 0, y: 7, width: 36, height: 23)
        m.addSublayer(n); layer.addSublayer(m); return m
    }
}
