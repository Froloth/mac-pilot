// mac-tutor geometry and color tokens. Pure CoreGraphics math, no windows: every rect is in AppKit global
// coordinates (origin at the bottom-left of the primary screen, y grows upward) unless a name says otherwise.
import CoreGraphics
import Foundation

enum TutorPaneDock: String { case right, left, bottom, screenCorner = "screen_corner", user }

struct TutorPanePlacement: Equatable { let frame: CGRect; let dock: TutorPaneDock }
struct TutorCalloutPlacement: Equatable { let frame: CGRect; let side: TutorEdge; let fits: Bool }

struct TutorCutout: Equatable {
    /// Cutout around the target (5 pt outset) clipped to the window; `.null` when the target is outside the window.
    let rect: CGRect
    let cornerRadius: CGFloat
    /// Window edges that clip the outset target rect.
    let clippedEdges: [TutorEdge]
    /// Set when the target lies entirely outside the window: the edge to point the indicator at.
    let offscreenEdge: TutorEdge?
}

/// sRGB color token, 0...1 components.
struct TutorRGB: Equatable {
    let r: Double, g: Double, b: Double
    init(_ hex: UInt32) { r = Double((hex >> 16) & 0xff) / 255; g = Double((hex >> 8) & 0xff) / 255; b = Double(hex & 0xff) / 255 }
    var relativeLuminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
}

/// Design tokens (docs/design/mac-tutor.md §5.1, synced with Figma `mac-tutor / Semantic`).
/// Ring colors are semantic accents (non-text, ≥ 3:1). Status text uses `ink/*` tokens that keep WCAG AA ≥ 4.5:1
/// on both tinted and opaque status chips in Light and Dark appearances.
enum TutorPalette {
    static func ring(_ tone: TutorTone, dark: Bool) -> TutorRGB {
        switch tone {
        case .active: TutorRGB(dark ? 0x0A84FF : 0x007AFF)
        case .verified: TutorRGB(dark ? 0x30D158 : 0x248A3D)
        case .protected: TutorRGB(dark ? 0x7D7AFF : 0x4B48C9)
        case .warning: TutorRGB(dark ? 0xFF9F0A : 0xB25000)
        }
    }
    /// Figma `ink/*`: Light #0058BC / #1A6E2E / #3F3CB8 / #8F4000; Dark #5AA9FF / #4FE07A / #A09EFF / #FFB340.
    static func text(_ tone: TutorTone, dark: Bool) -> TutorRGB {
        switch tone {
        case .active: TutorRGB(dark ? 0x5AA9FF : 0x0058BC)
        case .verified: TutorRGB(dark ? 0x4FE07A : 0x1A6E2E)
        case .protected: TutorRGB(dark ? 0xA09EFF : 0x3F3CB8)
        case .warning: TutorRGB(dark ? 0xFFB340 : 0x8F4000)
        }
    }
    /// Opaque background of the status chip and callout pill.
    static func chipBackground(dark: Bool) -> TutorRGB { TutorRGB(dark ? 0x1C1C1E : 0xFFFFFF) }
    /// Figma `fill.verified`: filled primary 다음/완료 button once a step is verified; white title on it (5.33:1).
    static let verifiedFill = TutorRGB(0x1E7B34)
    static let white = TutorRGB(0xFFFFFF)
    static func scrimAlpha(dark: Bool) -> Double { dark ? 0.34 : 0.22 }
}

enum TutorLayout {
    static let paneWidth: CGFloat = 340, collapsedHeight: CGFloat = 44, minPaneHeight: CGFloat = 208
    static let maxPaneHeight: CGFloat = 340, maxExpandedPaneHeight: CGFloat = 460, checklistMaxHeight: CGFloat = 136
    static let dockGap: CGFloat = 12, cutoutOutset: CGFloat = 5, cutoutRadius: CGFloat = 10
    static let spotlightMargin: CGFloat = 16, calloutGap: CGFloat = 6

    /// WCAG 2.x contrast ratio, 1...21.
    static func contrastRatio(foreground: TutorRGB, background: TutorRGB) -> Double {
        let a = foreground.relativeLuminance, b = background.relativeLuminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Converts an AX/CGWindow rect (top-left origin of the primary screen, y down) into AppKit global coordinates.
    static func appKitRect(fromTopLeft r: CGRect, primaryScreenHeight h: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    static func clamp(_ r: CGRect, into bounds: CGRect) -> CGRect {
        var o = r.origin
        o.x = min(max(o.x, bounds.minX), max(bounds.minX, bounds.maxX - r.width))
        o.y = min(max(o.y, bounds.minY), max(bounds.minY, bounds.maxY - r.height))
        return CGRect(origin: o, size: r.size)
    }

    private static func overlaps(_ a: CGRect, _ b: CGRect?) -> Bool {
        guard let b, !b.isNull, !b.isEmpty else { return false }
        return a.intersection(b).width > 0.5 && a.intersection(b).height > 0.5
    }

    /// Smart docking: right of the window (top-aligned), then left, then below (right-aligned), then the top-right of the
    /// visible frame. A candidate must fit horizontally on screen and miss the target control; a dragged pane keeps its origin.
    static func placePane(windowFrame: CGRect, targetFrame: CGRect?, screenVisibleFrame vis: CGRect, paneSize: CGSize,
                          userOrigin: CGPoint?) -> TutorPanePlacement {
        if let userOrigin {
            return TutorPanePlacement(frame: clamp(CGRect(origin: userOrigin, size: paneSize), into: vis), dock: .user)
        }
        let obstacle = targetFrame?.insetBy(dx: -cutoutOutset, dy: -cutoutOutset)
        let w = paneSize.width, h = paneSize.height, top = windowFrame.maxY - h
        let docked: [(TutorPaneDock, CGRect)] = [
            (.right, CGRect(x: windowFrame.maxX + dockGap, y: top, width: w, height: h)),
            (.left, CGRect(x: windowFrame.minX - dockGap - w, y: top, width: w, height: h)),
            (.bottom, CGRect(x: windowFrame.maxX - w, y: windowFrame.minY - dockGap - h, width: w, height: h)),
        ]
        for (dock, raw) in docked {
            // Horizontal fit is required (a clamped side dock would slide over the window); vertical position may clamp.
            guard raw.minX >= vis.minX, raw.maxX <= vis.maxX else { continue }
            if dock == .bottom, raw.minY < vis.minY { continue }
            let frame = clamp(raw, into: vis)
            if !overlaps(frame, obstacle) { return TutorPanePlacement(frame: frame, dock: dock) }
        }
        let corners = [CGPoint(x: vis.maxX - w - dockGap, y: vis.maxY - h - dockGap), CGPoint(x: vis.minX + dockGap, y: vis.maxY - h - dockGap),
                       CGPoint(x: vis.maxX - w - dockGap, y: vis.minY + dockGap), CGPoint(x: vis.minX + dockGap, y: vis.minY + dockGap)]
            .map { clamp(CGRect(origin: $0, size: paneSize), into: vis) }
        return TutorPanePlacement(frame: corners.first { !overlaps($0, obstacle) } ?? corners[0], dock: .screenCorner)
    }

    /// Callout pill beside the cutout: above, then below, right, left; inside the window and never over the target.
    static func placeCallout(targetFrame: CGRect, windowFrame: CGRect, calloutSize s: CGSize) -> TutorCalloutPlacement {
        let t = targetFrame.insetBy(dx: -cutoutOutset, dy: -cutoutOutset), g = calloutGap
        let candidates: [(TutorEdge, CGRect)] = [
            (.top, CGRect(x: t.midX - s.width / 2, y: t.maxY + g, width: s.width, height: s.height)),
            (.bottom, CGRect(x: t.midX - s.width / 2, y: t.minY - g - s.height, width: s.width, height: s.height)),
            (.right, CGRect(x: t.maxX + g, y: t.midY - s.height / 2, width: s.width, height: s.height)),
            (.left, CGRect(x: t.minX - g - s.width, y: t.midY - s.height / 2, width: s.width, height: s.height)),
        ]
        var best: (TutorEdge, CGRect, CGFloat)?
        for (side, raw) in candidates {
            // Slide along the free axis only, so the pill keeps its side of the target.
            var r = raw
            if side == .top || side == .bottom {
                r.origin.x = min(max(r.minX, windowFrame.minX), windowFrame.maxX - s.width)
            } else {
                r.origin.y = min(max(r.minY, windowFrame.minY), windowFrame.maxY - s.height)
            }
            let inside = windowFrame.contains(r), hit = r.intersection(t)
            if inside && !overlaps(r, t) { return TutorCalloutPlacement(frame: r, side: side, fits: true) }
            let cost = (hit.isNull ? 0 : hit.width * hit.height) + (inside ? 0 : 1_000_000)
            if best == nil || cost < best!.2 { best = (side, r, cost) }
        }
        let fallback = clamp(best!.1, into: windowFrame)
        return TutorCalloutPlacement(frame: fallback, side: best!.0, fits: false)
    }

    /// The spotlight hole: the target outset by 5 pt with a 10 pt radius, clipped to the window, plus off-screen detection.
    static func spotlightCutout(targetFrame: CGRect, windowFrame: CGRect) -> TutorCutout {
        let outset = targetFrame.insetBy(dx: -cutoutOutset, dy: -cutoutOutset)
        let visible = targetFrame.intersection(windowFrame)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else {
            let distances: [(TutorEdge, CGFloat)] = [(.top, targetFrame.minY - windowFrame.maxY), (.bottom, windowFrame.minY - targetFrame.maxY),
                                                     (.right, targetFrame.minX - windowFrame.maxX), (.left, windowFrame.minX - targetFrame.maxX)]
            let edge = distances.max { $0.1 < $1.1 }!.0
            return TutorCutout(rect: .null, cornerRadius: cutoutRadius, clippedEdges: [edge], offscreenEdge: edge)
        }
        var clipped: [TutorEdge] = []
        if outset.maxY > windowFrame.maxY { clipped.append(.top) }
        if outset.minY < windowFrame.minY { clipped.append(.bottom) }
        if outset.minX < windowFrame.minX { clipped.append(.left) }
        if outset.maxX > windowFrame.maxX { clipped.append(.right) }
        return TutorCutout(rect: outset.intersection(windowFrame), cornerRadius: cutoutRadius, clippedEdges: clipped, offscreenEdge: nil)
    }

    /// Spotlight panel frame: the target window plus a margin for the glow and callout, kept on its screen.
    static func spotlightFrame(windowFrame: CGRect, screenFrame: CGRect) -> CGRect {
        let r = windowFrame.insetBy(dx: -spotlightMargin, dy: -spotlightMargin).intersection(screenFrame)
        return r.isNull ? windowFrame : r
    }

    /// Where the off-screen indicator sits: centered on the window edge the target lies beyond, inset into the window.
    static func edgeIndicator(edge: TutorEdge, windowFrame w: CGRect, size s: CGSize) -> CGRect {
        let inset: CGFloat = 10
        switch edge {
        case .top: return CGRect(x: w.midX - s.width / 2, y: w.maxY - inset - s.height, width: s.width, height: s.height)
        case .bottom: return CGRect(x: w.midX - s.width / 2, y: w.minY + inset, width: s.width, height: s.height)
        case .left: return CGRect(x: w.minX + inset, y: w.midY - s.height / 2, width: s.width, height: s.height)
        case .right: return CGRect(x: w.maxX - inset - s.width, y: w.midY - s.height / 2, width: s.width, height: s.height)
        }
    }
}
