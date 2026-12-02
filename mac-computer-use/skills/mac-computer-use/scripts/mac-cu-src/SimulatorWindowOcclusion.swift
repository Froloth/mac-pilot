import AppKit

/// Subtract opaque window rectangles; any remaining on-display area means the LCD is still visible.
func simulatorVisibleArea(_ target: CGRect, displays: [CGRect], covers: [CGRect]) -> CGFloat {
    var exposed = displays.map { target.intersection($0) }.filter { !$0.isEmpty }
    for cover in covers {
        exposed = exposed.flatMap { r -> [CGRect] in
            let o = r.intersection(cover)
            guard !o.isEmpty else { return [r] }
            return [CGRect(x: r.minX, y: r.minY, width: r.width, height: o.minY - r.minY),
                    CGRect(x: r.minX, y: o.maxY, width: r.width, height: r.maxY - o.maxY),
                    CGRect(x: r.minX, y: o.minY, width: o.minX - r.minX, height: o.height),
                    CGRect(x: o.maxX, y: o.minY, width: r.maxX - o.maxX, height: o.height)].filter { !$0.isEmpty }
        }
        if exposed.isEmpty { return 0 }
    }
    return exposed.reduce(0) { $0 + $1.width * $1.height }
}
func simulatorOcclusionCovers(_ windows: [[String: Any]], ignoring: Set<Int>, shapedWindows: [Int: [CGRect]]) -> [CGRect] {
    windows.flatMap { entry -> [CGRect] in
        let number = entry[kCGWindowNumber as String] as? Int ?? -1
        guard !ignoring.contains(number), entry[kCGWindowOwnerName as String] as? String != "focus-overlay",
              (entry[kCGWindowAlpha as String] as? Double ?? 1) >= 1,
              (entry[kCGWindowLayer as String] as? Int ?? 0) >= 0 else { return [] }
        if let shape = shapedWindows[number] { return shape }
        return (entry[kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:)).map { [$0] } ?? []
    }
}
func simulatorWindowNeedsPreview(_ window: NSWindow, ignoring: Set<Int>, contentFrame: CGRect? = nil,
                                 shapedWindows: [Int: [CGRect]] = [:]) -> Bool {
    guard !window.isMiniaturized, window.isVisible, window.isOnActiveSpace else { return true }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    guard let index = windows.firstIndex(where: { $0[kCGWindowNumber as String] as? Int == window.windowNumber }),
          let windowBounds = (windows[index][kCGWindowBounds as String] as? NSDictionary).flatMap(CGRect.init(dictionaryRepresentation:))
    else { return !window.occlusionState.contains(.visible) }
    let top = NSScreen.screens.first?.frame.maxY ?? 0
    let flip = { (r: CGRect) in CGRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height) }
    let covers = simulatorOcclusionCovers(Array(windows[..<index]), ignoring: ignoring, shapedWindows: shapedWindows.mapValues { $0.map(flip) })
    return (contentFrame != nil || !window.occlusionState.contains(.visible)) &&
        simulatorVisibleArea(contentFrame.map(flip) ?? windowBounds, displays: NSScreen.screens.map { flip($0.frame) }, covers: covers) == 0
}
