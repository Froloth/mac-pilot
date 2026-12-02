import AppKit

struct SimulatorDeviceAppearance {
    enum Family { case phone, tablet, watch, other }
    let family: Family
    let resources: URL?
    init(typeName: String, resources: URL? = nil) {
        family = typeName.contains("Watch") ? .watch : typeName.contains("iPad") ? .tablet
            : typeName.contains("iPhone") ? .phone : .other
        self.resources = resources
    }
    var bezel: CGFloat { family == .watch ? 7 : family == .tablet ? 6 : 5 }
    var fallbackCorner: CGFloat { family == .watch ? 45 : family == .phone ? 48 : 20 }
    func mask(for points: CGSize, rotation: String) -> SimulatorDeviceMask? {
        guard let resources else { return nil }
        let p = rotation == "rot90" || rotation == "rot270" ? CGSize(width: points.height, height: points.width) : points
        let files = (try? FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "pdf" && !$0.lastPathComponent.hasPrefix("sensor_") }
            .compactMap(SimulatorDeviceMask.init)
            .min { abs($0.aspect - p.width / p.height) < abs($1.aspect - p.width / p.height) }
    }
}

func simulatorDeviceAppearance(_ device: NSObject) -> SimulatorDeviceAppearance {
    let type = device.value(forKey: "deviceType") as? NSObject
    let name = type?.responds(to: NSSelectorFromString("name")) == true ? type?.value(forKey: "name") as? String ?? "" : ""
    let path = "/Library/Developer/CoreSimulator/Profiles/DeviceTypes/\(name).simdevicetype/Contents/Resources"
    return SimulatorDeviceAppearance(typeName: name, resources: URL(fileURLWithPath: path))
}

final class SimulatorDeviceMask {
    let bitmap: NSBitmapImageRep
    let image: CGImage
    var aspect: CGFloat { CGFloat(bitmap.pixelsWide) / CGFloat(bitmap.pixelsHigh) }
    var cornerFraction: CGFloat {
        let firstOpaque = (0..<bitmap.pixelsWide / 2).first { (bitmap.colorAt(x: $0, y: 0)?.alphaComponent ?? 0) > 0.5 } ?? 0
        return CGFloat(firstOpaque) / CGFloat(bitmap.pixelsWide)
    }
    init?(_ url: URL) {
        guard let data = NSImage(contentsOf: url)?.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: data), let image = bitmap.cgImage else { return nil }
        self.bitmap = bitmap
        self.image = image
    }
    func contains(_ point: CGPoint, size: CGSize, rotation: String) -> Bool {
        var (u, v) = (point.x / size.width, point.y / size.height)
        switch rotation {
        case "rot90": (u, v) = (v, 1 - u)
        case "rot180": (u, v) = (1 - u, 1 - v)
        case "rot270": (u, v) = (1 - v, u)
        default: break
        }
        let x = min(bitmap.pixelsWide - 1, max(0, Int(u * CGFloat(bitmap.pixelsWide))))
        let y = min(bitmap.pixelsHigh - 1, max(0, Int(v * CGFloat(bitmap.pixelsHigh))))
        return (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1
    }
}

struct SimulatorDeviceLayout { let body, lcd, tools, handle, controls, rail, resize: CGRect }
let simulatorToolboxWidth: CGFloat = 360, simulatorToolboxHeight: CGFloat = 576
let simulatorToolboxMinimumSize = CGSize(width: 280, height: 344)
let simulatorToolboxGap: CGFloat = 28, simulatorToolboxRim: CGFloat = 12, simulatorChromeWidth: CGFloat = 304
let simulatorHandleSpace: CGFloat = 56, simulatorControlSpace: CGFloat = 80, simulatorRailSpace: CGFloat = 88

func simulatorToolboxSize(forLCD lcd: CGSize, bezel: CGFloat) -> CGSize {
    let h = min(simulatorToolboxHeight, max(simulatorToolboxMinimumSize.height, lcd.height + 2 * bezel))
    return CGSize(width: max(simulatorToolboxMinimumSize.width, simulatorToolboxWidth * h / simulatorToolboxHeight), height: h)
}
private func simulatorLegacyScroller(_ needs: Bool) -> CGFloat {
    needs && NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
}

func simulatorLCDContentSize(forLCD lcd: CGSize, bezel: CGFloat, toolsVisible: Bool,
                             focused: Bool = false, externalToolbar: Bool = false) -> CGSize {
    let body = CGSize(width: lcd.width + 2 * bezel, height: lcd.height + 2 * bezel)
    let right: CGFloat = focused || externalToolbar ? 0 : simulatorRailSpace
    if toolsVisible || externalToolbar {
        let tools = simulatorToolboxSize(forLCD: lcd, bezel: bezel)
        let extraH: CGFloat = focused ? 0 : (externalToolbar ? 48 : simulatorControlSpace)
        return CGSize(width: max(simulatorChromeWidth, body.width + right) + 32 + (toolsVisible ? simulatorToolboxGap + tools.width : 0),
                      height: max(body.height, toolsVisible ? tools.height : 0) + 32 + simulatorHandleSpace + extraH)
    }
    let bottom: CGFloat = focused ? 0 : 60 + simulatorLegacyScroller(min(272, max(1, body.width)) - 8 < 264)
    return CGSize(width: max(simulatorChromeWidth, body.width) + right + 32,
                  height: max(body.height, focused ? 0 : 332) + 32 + simulatorHandleSpace + bottom)
}

func simulatorDeviceLayout(in size: CGSize, screen: CGSize, bezel: CGFloat, toolsVisible: Bool, focused: Bool = false,
                           lcdSizeLimit: CGSize? = nil, externalToolbar: Bool = false, actionCount: Int = 7) -> SimulatorDeviceLayout {
    let aspect = max(1, screen.width) / max(1, screen.height)
    let right: CGFloat = focused || externalToolbar ? 0 : simulatorRailSpace
    let top = size.height - 16 - simulatorHandleSpace, limit = lcdSizeLimit?.height ?? .greatestFiniteMagnitude
    let legacy = toolsVisible || externalToolbar
    let availW = max(1, size.width - 32 - 2 * bezel - right - (toolsVisible ? simulatorToolboxGap : 0)), toolLimit = max(0, availW - 1)
    var wH = availW / aspect
    if toolsVisible {
        let minW = min(toolLimit, simulatorToolboxMinimumSize.width), maxW = min(toolLimit, simulatorToolboxWidth)
        let r = simulatorToolboxWidth / simulatorToolboxHeight
        wH = (availW - minW) / aspect
        if (wH + 2 * bezel) * r > minW {
            wH = (availW - 2 * bezel * r) / (aspect + r)
            if (wH + 2 * bezel) * r > maxW { wH = (availW - maxW) / aspect }
        }
    }
    let tentH = max(1, min(wH, size.height - 32 - simulatorHandleSpace - (focused ? 0 : 60) - 2 * bezel, limit))
    let barH = legacy ? 0 : 52 + (focused ? 0 : simulatorLegacyScroller(min(272, max(1, tentH * aspect + 2 * bezel)) - 8 < 264))
    let bottom: CGFloat = focused ? 0 : legacy ? (externalToolbar ? 48 : simulatorControlSpace) : barH + 8
    let availH = max(1, size.height - 32 - simulatorHandleSpace - bottom), height = max(1, min(wH, availH - 2 * bezel, limit))
    let lcd = CGSize(width: height * aspect, height: height), pref = simulatorToolboxSize(forLCD: lcd, bezel: bezel)
    let toolSize = CGSize(width: min(toolLimit, pref.width), height: max(1, min(pref.height, availH)))
    let extra = toolsVisible ? simulatorToolboxGap + toolSize.width : 0
    let mainW = legacy ? max(min(simulatorChromeWidth, size.width - 32 - extra), lcd.width + 2 * bezel + right)
        : max(lcd.width + 2 * bezel, min(simulatorChromeWidth, max(1, size.width - 32 - right)))
    let left = (size.width - mainW - (legacy ? extra : right)) / 2
    let body = CGRect(x: left + (mainW - (legacy ? right : 0) - lcd.width - 2 * bezel) / 2,
                      y: top - lcd.height - 2 * bezel, width: lcd.width + 2 * bezel, height: lcd.height + 2 * bezel)
    if legacy {
        let handleW = min(mainW, 380), controlsW = min(mainW, simulatorChromeWidth)
        return SimulatorDeviceLayout(body: body, lcd: body.insetBy(dx: bezel, dy: bezel),
            tools: CGRect(x: left + mainW, y: top - toolSize.height, width: simulatorToolboxGap + toolSize.width, height: toolSize.height),
            handle: CGRect(x: left + (mainW - handleW) / 2, y: top + 16, width: handleW, height: 40),
            controls: CGRect(x: left + (mainW - controlsW) / 2, y: body.minY - 72, width: controlsW, height: 60),
            rail: CGRect(x: body.maxX + 16, y: top - min(200, body.height), width: 48, height: min(200, body.height)),
            resize: CGRect(x: externalToolbar ? body.maxX - 36 : body.maxX + 16, y: max(2, body.minY - 42), width: 36, height: 36))
    }
    let shoulder = min(28, min(body.width, body.height) * 0.08 + bezel)
    let handleW = min(304, max(1, body.width - 2 * shoulder)), barW = min(272, max(1, body.width))
    let rows = max(1, floor((body.height - shoulder - 48) / 44)), controlsH = min(CGFloat(actionCount), rows) * 44 + 8
    let ctrlW = 56 + simulatorLegacyScroller(CGFloat(actionCount) > rows)
    return SimulatorDeviceLayout(body: body, lcd: body.insetBy(dx: bezel, dy: bezel),
        tools: CGRect(x: body.maxX + simulatorToolboxGap, y: body.minY, width: simulatorToolboxWidth, height: min(availH, simulatorToolboxHeight)),
        handle: CGRect(x: body.midX - handleW / 2, y: body.maxY, width: handleW, height: 44),
        controls: CGRect(x: body.maxX, y: body.maxY - shoulder - controlsH, width: ctrlW, height: controlsH),
        rail: CGRect(x: body.midX - barW / 2, y: body.minY - barH, width: barW, height: barH),
        resize: CGRect(x: body.maxX + 20, y: body.minY + 2, width: 36, height: 36))
}

func simulatorConstrainedFrame(_ frame: CGRect, to visible: CGRect) -> CGRect {
    let size = CGSize(width: min(frame.width, visible.width), height: min(frame.height, visible.height))
    return CGRect(x: min(max(frame.minX, visible.minX), visible.maxX - size.width),
                  y: min(max(frame.maxY - size.height, visible.minY), visible.maxY - size.height), width: size.width, height: size.height)
}
