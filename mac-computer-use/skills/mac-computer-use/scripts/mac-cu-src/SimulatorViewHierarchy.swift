import Foundation
import CoreFoundation

private let vhNodeLimit = 20_000, vhDepthLimit = 512, vhMaxEnc = 4 * 1024 * 1024, vhMaxTotEnc = 16 * 1024 * 1024, vhMaxDec = 128 * 1024 * 1024
private let vhB64 = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
private let vhDepths: [Int: [Int]] = [0: [1, 2, 4, 8, 16], 2: [8, 16], 3: [1, 2, 4, 8], 4: [8, 16], 6: [8, 16]]
private struct TextureRejection: Error { let reason: String }

private func vhNum(_ v: Any?) -> NSNumber? { (v as? NSNumber).flatMap { CFGetTypeID($0) != CFBooleanGetTypeID() ? $0 : nil } }
private func vhIsBool(_ v: Any?) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false }
private func vhUUID(_ v: Any?) -> String? { (v as? String).flatMap { UUID(uuidString: $0) != nil ? $0 : nil } }
private func vhInt(_ v: Any?, max: Double) -> NSNumber? { vhNum(v).flatMap { (0...max).contains($0.doubleValue) && $0.doubleValue.rounded() == $0.doubleValue ? $0 : nil } }
private func vhFinite(_ v: Any?) -> Double? { ((v as? String).flatMap(Double.init) ?? (v as? NSNumber)?.doubleValue).flatMap { $0.isFinite ? $0 : nil } }
private func vhNull(_ v: Any?) -> Any { v ?? NSNull() }

/// Validates base64 and decodes only the PNG signature + IHDR + CRC (never full pixels).
private func vhDecodePNG(data: String, pw: Double, ph: Double, captureID: String, nodeID: String) throws -> (asset: [String: Any], w: Int, h: Int) {
    let bytes = data.utf8, pad = bytes.reversed().prefix { $0 == 61 }.count, tail = String(data.suffix(4))
    guard bytes.count >= 44, bytes.count % 4 == 0, pad <= 2, bytes.dropLast(pad).allSatisfy(vhB64.contains),
          let tailBytes = Data(base64Encoded: tail), tailBytes.base64EncodedString() == tail,
          let hdr = Data(base64Encoded: String(data.prefix(44))), hdr.count == 33,
          hdr.prefix(16).elementsEqual([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]) else {
        throw TextureRejection(reason: "Invalid base64 or PNG IHDR.")
    }
    func u32(_ o: Int) -> Int { hdr[o..<(o + 4)].reduce(0) { ($0 << 8) | Int($1) } }
    let crc = hdr[12..<29].reduce(UInt32(0xffffffff)) { acc, b in
        (0..<8).reduce(acc ^ UInt32(b)) { c, _ in (c >> 1) ^ ((c & 1) == 1 ? 0xedb88320 : 0) }
    } ^ 0xffffffff
    guard UInt32(u32(29)) == crc, vhDepths[Int(hdr[25])]?.contains(Int(hdr[24])) == true,
          hdr[26] == 0, hdr[27] == 0, hdr[28] <= 1 else { throw TextureRejection(reason: "Invalid PNG IHDR fields or checksum.") }
    let w = u32(16), h = u32(20)
    guard (1...4096).contains(w), (1...4096).contains(h) else { throw TextureRejection(reason: "PNG dimensions exceed the texture budget.") }
    return (["format": "png", "encoding": "base64", "data": data, "pixelWidth": w, "pixelHeight": h, "pointWidth": pw, "pointHeight": ph,
             "sourceProperty": "snapshotImage", "descendantContent": "unknown", "captureID": captureID, "nodeID": nodeID], w, h)
}

/// Typed, bounded host scope. Equality never substitutes for a fresh native observation.
struct SimulatorViewInspectionScope: Equatable {
    let deviceID, bootIdentity, displayID, presentation, runtime: String, generation: UInt64
    init(_ wire: [String: Any]) throws {
        guard Set(wire.keys) == ["deviceID", "bootIdentity", "displayID", "presentation", "generation", "runtime"],
              let n = vhNum(wire["generation"]), !String(cString: n.objCType).contains(where: { "fd".contains($0) }),
              !n.stringValue.hasPrefix("-"), let generation = UInt64(n.stringValue) else {
            throw ToolError("Invalid inspection scope generation or fields.")
        }
        func text(_ k: String) throws -> String {
            guard let v = wire[k] as? String, !v.isEmpty, v.utf8.count <= 1024 else { throw ToolError("Invalid inspection scope identity.") }
            return v
        }
        deviceID = try text("deviceID"); bootIdentity = try text("bootIdentity"); displayID = try text("displayID")
        presentation = try text("presentation"); runtime = try text("runtime"); self.generation = generation
    }
}

/// Converts a DebugHierarchy response, not an accessibility tree. Addresses are scoped to this capture.
func simulatorViewHierarchySnapshot(groups: [String: Any], pid: Int32, captureID: String,
                                    capturedAt: String, geometry: [String: Any]? = nil) throws -> [String: Any] {
    guard pid > 0, !captureID.isEmpty, !capturedAt.isEmpty,
          let windows = (groups["com.apple.UIKit.UIWindow"] as? [String: Any])?["debugHierarchyObjects"] as? [Any] else {
        throw ToolError("View hierarchy response has no recognizable window group.")
    }
    let geomNodes = geometry?["nodes"] as? [String: Any] ?? [:]
    var candidates: [(String, [String: Any])] = [], ids = Set<String>()
    func parse(_ raw: Any, parent: String?, order: Int, depth: Int) throws -> [String: Any] {
        guard depth <= vhDepthLimit, ids.count < vhNodeLimit, let obj = raw as? [String: Any],
              let id = obj["objectID"] as? String, !id.isEmpty, ids.insert(id).inserted,
              let name = obj["className"] as? String, !name.isEmpty else {
            throw ToolError("View hierarchy response contains invalid or duplicate nodes.")
        }
        let props = obj["properties"] as? [[String: Any]] ?? []
        let imgs = props.filter { $0["propertyName"] as? String == "snapshotImage" }
        guard imgs.count <= 1 else { throw ToolError("Duplicate snapshotImage property.") }
        if let img = imgs.first { candidates.append((id, img)) }
        func prop(_ k: String) -> Any? { props.first { $0["propertyName"] as? String == k }?["propertyValue"] }
        let rf = prop("frame") as? [Any] ?? [], frame = rf.count == 4 ? rf.compactMap(vhFinite) : []
        let hidden = vhFinite(prop("hidden")).flatMap { $0 == 0 || $0 == 1 ? $0 == 1 : nil }
        var children: [[String: Any]]?
        if let group = obj["childGroup"] {
            guard let list = (group as? [String: Any])?["debugHierarchyObjects"] as? [Any] else {
                throw ToolError("View hierarchy response contains an invalid child group.")
            }
            children = try list.enumerated().map { try parse($0.element, parent: id, order: $0.offset, depth: depth + 1) }
        }
        let safeProps = props.map { p -> [String: Any] in
            guard p["propertyName"] as? String == "snapshotImage" else { return p }
            var copy = p, img = p["propertyValue"] as? [String: Any]
            img?.removeValue(forKey: "imageData"); copy["propertyValue"] = vhNull(img); return copy
        }
        return ["id": id, "className": name, "parentID": vhNull(parent), "siblingIndex": order, "properties": safeProps,
                "assetID": NSNull(), "textureUnavailableReason": "No captured snapshotImage.", "editToken": NSNull(),
                "editableProperties": [String](), "geometry": vhNull(geomNodes[id]), "frame": vhNull(frame.count == 4 ? frame : nil),
                "frameCoordinateSpace": "superview points", "hidden": vhNull(hidden), "alpha": vhNull(vhFinite(prop("alpha"))),
                "accessibilityIdentifier": vhNull(prop("accessibilityIdentifier") as? String),
                "accessibilityLabel": vhNull(prop("accessibilityLabel") as? String), "children": vhNull(children)]
    }
    var roots = try windows.enumerated().map { try parse($0.element, parent: nil, order: $0.offset, depth: 0) }
    var totalEnc = 0, budgetsOK = candidates.count <= 64
    for (_, p) in candidates {
        guard let len = ((p["propertyValue"] as? [String: Any])?["imageData"] as? String)?.utf8.count else { continue }
        if len > vhMaxEnc || totalEnc + len > vhMaxTotEnc { budgetsOK = false } else { totalEnc += len }
    }
    var assets: [String: [String: Any]] = [:], nodeAssets: [String: String] = [:], reasons: [String: String] = [:], decoded = 0
    for (id, prop) in candidates {
        guard budgetsOK else { reasons[id] = "Texture wire budget exceeded."; continue }
        guard prop["propertyFormat"] as? String == "image", prop["propertyRuntimeType"] as? String == "UIImage",
              vhNum(prop["fetchStatus"])?.doubleValue == 4, let val = prop["propertyValue"] as? [String: Any],
              let data = val["imageData"] as? String, let meta = val["metadata"] as? [String: Any],
              let pw = vhNum(meta["width"])?.doubleValue, let ph = vhNum(meta["height"])?.doubleValue,
              pw.isFinite, ph.isFinite, pw > 0, ph > 0 else {
            reasons[id] = "Image property or point dimensions unavailable."; continue
        }
        do {
            let (asset, w, h) = try vhDecodePNG(data: data, pw: pw, ph: ph, captureID: captureID, nodeID: id)
            guard decoded + w * h * 4 <= vhMaxDec else { throw TextureRejection(reason: "Decoded texture budget exceeded.") }
            decoded += w * h * 4; let aid = UUID().uuidString; assets[aid] = asset; nodeAssets[id] = aid
        } catch let rej as TextureRejection { reasons[id] = rej.reason }
    }
    if !candidates.isEmpty {
        func attach(_ node: [String: Any]) -> [String: Any] {
            var n = node; let id = node["id"] as! String
            if let aid = nodeAssets[id] { n["assetID"] = aid; n["textureUnavailableReason"] = NSNull() }
            else if let reason = reasons[id] { n["textureUnavailableReason"] = reason }
            if let kids = node["children"] as? [[String: Any]] { n["children"] = kids.map(attach) }
            return n
        }
        roots = roots.map(attach)
    }
    return ["captureID": captureID, "capturedAt": capturedAt, "pid": pid, "roots": roots,
            "identityScope": "capture and process lifetime only", "processLifetime": NSNull(), "appIdentity": NSNull(),
            "screenGeometry": NSNull(), "screenshot": NSNull(), "assets": assets, "editing": NSNull(),
            "capabilities": ["textures": !assets.isEmpty, "editableProperties": [String](), "reasons": ["Editing is not qualified."]],
            "coordinateLimit": "Frame is in superview points; transforms and screen conversion are unavailable."]
}

private func vhNormalizeSwiftUI(_ rawSection: Any, result: [String: Any], captureID: String, target: [String: Any],
                                nodes: [String: [String: Any]], assets: inout [String: [String: Any]],
                                nodeAssets: inout [String: String]) throws -> [String: Any] {
    guard var section = rawSection as? [String: Any], section["schemaVersion"] as? Int == 1,
          section["captureID"] as? String == captureID, let scope = section["inspectionScope"] as? [String: Any],
          let retScope = result["inspectionScope"] as? [String: Any], scope["deviceID"] as? String == target["deviceID"] as? String,
          var hosts = section["hosts"] as? [[String: Any]], hosts.count <= 64 else {
        throw ToolError("Invalid SwiftUI capture or inspection scope.")
    }
    guard try SimulatorViewInspectionScope(scope) == SimulatorViewInspectionScope(retScope) else { throw ToolError("Inspection scope differs.") }
    let validStatus = ["available", "empty", "unavailable", "error", "overbudget"]
    var hostIDs = Set<String>(), graphIDs = Set<String>(), graphCount = 0
    for i in hosts.indices {
        var host = hosts[i]
        guard let tok = host["hostingNodeID"] as? String, let node = nodes[tok], hostIDs.insert(tok).inserted,
              host["sceneID"] as? String == node["sceneID"] as? String, let graph = host["nodes"] as? [[String: Any]],
              let status = host["status"] as? String, validStatus.contains(status), (status == "available") == !graph.isEmpty,
              var ren = host["rendering"] as? [String: Any], ren["representation"] as? String == "hostingSubtreeComposite" else {
            throw ToolError("Invalid SwiftUI hosting association or outcome.")
        }
        graphCount += graph.count; guard graphCount <= 4096 else { throw ToolError("SwiftUI node budget exceeded.") }
        var localIDs = Set<String>()
        for (ord, item) in graph.enumerated() {
            guard let id = item["id"] as? String, id == "swiftui:\(captureID):\(tok):\(ord)", graphIDs.insert(id).inserted,
                  item["editToken"] == nil, item["editableProperties"] == nil,
                  let props = item["properties"] as? [[String: Any]], props.count <= 64,
                  let child = item["childOrdinal"] as? Int, child >= 0,
                  item["parentID"] is NSNull || (item["parentID"] as? String).map(localIDs.contains) == true else {
                throw ToolError("Invalid SwiftUI topology or authority.")
            }
            var propIDs = Set<UInt32>()
            for p in props {
                guard let n = vhInt(p["id"], max: Double(UInt32.max)), propIDs.insert(n.uint32Value).inserted,
                      p["attribute"] is [String: Any] else { throw ToolError("Invalid SwiftUI property ID or attribute.") }
            }
            localIDs.insert(id)
        }
        if ren["status"] as? String == "available" {
            guard ren["drawHierarchyReturned"] as? Bool == true, let data = ren["data"] as? String,
                  let pw = ren["pointWidth"] as? Double, let ph = ren["pointHeight"] as? Double else {
                throw ToolError("SwiftUI composite lacks a successful draw receipt.")
            }
            guard let pid = (target["pid"] as? NSNumber)?.int32Value, pid > 0, data.utf8.count <= vhMaxEnc,
                  pw.isFinite, ph.isFinite, pw > 0, ph > 0,
                  var asset = (try? vhDecodePNG(data: data, pw: pw, ph: ph, captureID: captureID, nodeID: tok))?.asset else {
                throw ToolError("SwiftUI composite PNG rejected.")
            }
            var cand = assets; if let old = nodeAssets[tok] { cand.removeValue(forKey: old) }
            let aid = UUID().uuidString
            asset["representation"] = "hostingSubtreeComposite"; asset["descendantContent"] = "all"
            asset["sourceProperty"] = "drawHierarchy(afterScreenUpdates:false)"; cand[aid] = asset
            let enc = cand.values.reduce(0) { $0 + (($1["data"] as? String)?.utf8.count ?? 0) }
            let pix = cand.values.reduce(0) { $0 + ($1["pixelWidth"] as? Int ?? 0) * ($1["pixelHeight"] as? Int ?? 0) * 4 }
            if cand.count <= 64 && enc <= vhMaxTotEnc && pix <= vhMaxDec { assets = cand; nodeAssets[tok] = aid; ren["assetID"] = aid }
            else { ren["status"] = "overbudget"; ren["reason"] = "Shared texture budget exceeded." }
        }
        ["data", "pointWidth", "pointHeight"].forEach { ren.removeValue(forKey: $0) }
        host["rendering"] = ren; hosts[i] = host
    }
    section["hosts"] = hosts; return section
}

/// Editable node identity comes only from the owned registry traversal, never an address join.
func simulatorEditableViewHierarchySnapshot(result: [String: Any], target: [String: Any]) throws -> [String: Any] {
    guard result["status"] as? String == "success", let captureID = vhUUID(result["captureID"]), let capturedAt = result["captureTime"] as? String,
          let retTgt = result["target"] as? [String: Any], NSDictionary(dictionary: retTgt).isEqual(to: target),
          var editing = result["editing"] as? [String: Any], editing["registryState"] as? String == "active",
          let expires = vhNum(editing["expiresAt"]), expires.doubleValue.isFinite,
          let raw = result["editableNodes"] as? [[String: Any]], !raw.isEmpty, raw.count <= vhNodeLimit,
          let cleanup = result["cleanup"] as? [String: Any], cleanup["childrenReaped"] as? Bool == true,
          cleanup["detach"] as? String == "success", (cleanup["recovery"] as? [String: Any])?["verified"] as? Bool == true else {
        throw ToolError("Editable capture lacks owned identity or verified cleanup.")
    }
    guard ["inspectionID", "ownerID", "targetEpoch"].allSatisfy({ vhUUID(editing[$0]) != nil && editing[$0] as? String == result[$0] as? String }) else {
        throw ToolError("Editable capture context differs.")
    }
    var nodes: [String: [String: Any]] = [:], children: [String: [String]] = [:], roots: [String] = []
    for node in raw {
        guard let id = vhUUID(node["editToken"]), node["id"] as? String == id, nodes[id] == nil,
              let name = node["className"] as? String, !name.isEmpty, name.utf8.count <= 512,
              vhUUID(node["windowToken"]) != nil, vhIsBool(node["hidden"]),
              let alpha = vhNum(node["alpha"])?.doubleValue, (0...1).contains(alpha),
              vhInt(node["siblingIndex"], max: Double(vhNodeLimit)) != nil else {
            throw ToolError("Invalid editable node identity or value.")
        }
        nodes[id] = node
        if node["parentToken"] is NSNull { roots.append(id) }
        else if let p = vhUUID(node["parentToken"]) { children[p, default: []].append(id) }
        else { throw ToolError("Invalid editable node parent.") }
    }
    guard nodes.values.allSatisfy({ n in
        (n["windowToken"] as? String).flatMap({ nodes[$0] }) != nil &&
        (n["parentToken"] is NSNull || (n["parentToken"] as? String).flatMap({ nodes[$0] }) != nil)
    }) else { throw ToolError("Editable node graph is incomplete.") }
    var assets: [String: [String: Any]] = [:], nodeAssets: [String: String] = [:], reasons: [String: String] = [:]
    let texState = result["textureCapture"] as? [String: Any]
    var texReason = texState?["reason"] as? String ?? "No matching texture was returned by the collector."
    if let groups = (result["hierarchy"] as? [String: Any])?["topLevelGroups"] as? [String: Any],
       let joins = result["textureJoins"] as? [String: [String: Any]], joins.count <= vhNodeLimit,
       case let tokens = joins.values.compactMap({ $0["nodeToken"] as? String }),
       tokens.count == joins.count, Set(tokens).count == joins.count,
       texState?["sameOperationIdentity"] as? Bool == true, let pid = target["pid"] as? NSNumber {
        do {
            let tex = try simulatorViewHierarchySnapshot(groups: groups, pid: pid.int32Value, captureID: captureID, capturedAt: capturedAt)
            let decoded = tex["assets"] as? [String: [String: Any]] ?? [:]; var seen = Set<String>()
            func join(_ raw: [String: Any]) {
                if let addr = raw["id"] as? String, let b = joins[addr], let tok = b["nodeToken"] as? String,
                   let node = nodes[tok], node["className"] as? String == b["className"] as? String,
                   raw["className"] as? String == b["className"] as? String,
                   (raw["parentID"] as? String) == (b["parentAddress"] as? String), seen.insert(tok).inserted {
                    let jp = (b["parentAddress"] as? String).flatMap { joins[$0]?["nodeToken"] as? String }
                    if (node["parentToken"] as? String) != jp { reasons[tok] = "Texture parent identity does not match the editable node." }
                    else if let aid = raw["assetID"] as? String, var asset = decoded[aid] {
                        asset["nodeID"] = tok; asset["identityJoin"] = "same operation; retained live view and verified class/parent graph"
                        assets[aid] = asset; nodeAssets[tok] = aid
                    } else { reasons[tok] = raw["textureUnavailableReason"] as? String }
                }
                for child in raw["children"] as? [[String: Any]] ?? [] { join(child) }
            }
            for root in tex["roots"] as? [[String: Any]] ?? [] { join(root) }
        } catch { texReason = "Texture hierarchy was rejected: \(error)" }
    }
    var swiftUI: [String: Any]?
    if let rawSec = result["swiftUI"] {
        swiftUI = try vhNormalizeSwiftUI(rawSec, result: result, captureID: captureID, target: target, nodes: nodes, assets: &assets, nodeAssets: &nodeAssets)
    } else if result["swiftUIRaw"] != nil || result["inspectionScope"] != nil { throw ToolError("SwiftUI section was not normalized.") }
    var visited = Set<String>()
    func order(_ id: String) -> Int { nodes[id]?["siblingIndex"] as? Int ?? 0 }
    func build(_ id: String, window: String, depth: Int) throws -> [String: Any] {
        guard depth <= vhDepthLimit, visited.insert(id).inserted, var node = nodes[id],
              node["windowToken"] as? String == window else { throw ToolError("Editable graph has a cycle, depth overflow, or changed window.") }
        node["parentID"] = node.removeValue(forKey: "parentToken")
        node["children"] = try (children[id] ?? []).sorted { order($0) < order($1) }.map { try build($0, window: window, depth: depth + 1) }
        node["editableProperties"] = ["hidden", "alpha"]
        node["properties"] = [["propertyName": "hidden", "propertyValue": node["hidden"]!], ["propertyName": "alpha", "propertyValue": node["alpha"]!]]
        node["assetID"] = vhNull(nodeAssets[id])
        node["textureUnavailableReason"] = nodeAssets[id] == nil ? (reasons[id] ?? texReason) : NSNull()
        node["frameCoordinateSpace"] = "superview points"; node["accessibilityIdentifier"] = NSNull(); node["accessibilityLabel"] = NSNull()
        return node
    }
    let tree = try roots.sorted { order($0) < order($1) }.map { try build($0, window: $0, depth: 0) }
    guard visited.count == nodes.count else { throw ToolError("Editable capture has unreachable nodes.") }
    let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    editing["expiresAt"] = iso.string(from: Date(timeIntervalSince1970: expires.doubleValue))
    let hasHost = nodes.values.contains { let n = $0["className"] as? String ?? ""; return n.hasPrefix("_TtGC7SwiftUI14_UIHostingView") || n.hasPrefix("SwiftUI._UIHostingView<") }
    let limits = hasHost && swiftUI == nil ? ["SwiftUI 텍스트·도형이 텍스처에서 누락될 수 있습니다. 트리는 UIKit 뷰 계층입니다."] : []
    var snap: [String: Any] = ["captureID": captureID, "capturedAt": capturedAt, "processLifetime": target, "roots": tree, "assets": assets,
                               "editing": editing, "screenGeometry": NSNull(), "verified": false, "overlayEnabled": false,
                               "capabilities": ["textures": !assets.isEmpty, "editableProperties": ["hidden", "alpha"],
                                                "renderingLimitations": limits, "reasons": limits + (assets.isEmpty ? [texReason] : [])]]
    if let swiftUI { snap["swiftUI"] = swiftUI; snap["inspectionScope"] = swiftUI["inspectionScope"] }
    return snap
}
