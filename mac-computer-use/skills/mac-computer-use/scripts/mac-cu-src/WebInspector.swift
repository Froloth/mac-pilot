// Remote Web Inspector for WKWebView pages in iOS Simulator and USB device apps without Safari.
import AppKit
import Security

struct InspectorError: Error, CustomStringConvertible { let description: String; init(_ d: String) { description = d } }
private var errnoText: String { String(cString: strerror(errno)) }
private func dlog(_ s: @autoclosure () -> String) { if currentSession?.env["MAC_CU_WEBINSPECTOR_DEBUG"] != nil { fputs("[webinspector] \(s())\n", stderr) } }
private func pollFD(_ fd: Int32, _ ev: Int32, _ ms: Int32 = 500) { var p = pollfd(fd: fd, events: Int16(ev), revents: 0); poll(&p, 1, ms) }
private func plistData(_ obj: Any, _ fmt: PropertyListSerialization.PropertyListFormat = .xml) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: obj, format: fmt, options: 0)
}
private func plistDict(_ data: Data) throws -> [String: Any] {
    try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
}
private func runTool(_ path: String, _ args: [String], input: Data? = nil) throws -> Data {
    let p = Process(), out = Pipe(), inp = Pipe()
    p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    (p.standardOutput, p.standardError, p.standardInput) = (out, FileHandle.nullDevice, inp)
    try p.run()
    if let input { inp.fileHandleForWriting.write(input) }
    try? inp.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw InspectorError("\(path) exited with \(p.terminationStatus).") }
    return data
}

// MARK: - Socket stream (+ optional SecureTransport TLS)

final class FDStream {
    let fd: Int32
    private var tls: SSLContext?, closed = false
    private let fdLock = NSLock(), tlsLock = NSLock()
    init(fd: Int32) { self.fd = fd; var one: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
    deinit { close() }

    static func unix(_ path: String) throws -> FDStream {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0); guard fd >= 0 else { throw InspectorError("No socket: \(errnoText)") }
        let stream = FDStream(fd: fd)
        guard path.utf8CString.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { throw InspectorError("The socket path is too long.") }
        guard withAddress(URL(fileURLWithPath: path), { connect(fd, $0, $1) }) == 0 else { throw InspectorError("No connection to \(path): \(errnoText)") }
        return stream
    }
    func close() { fdLock.withLock { guard !closed else { return }; closed = true; shutdown(fd, SHUT_RDWR); Darwin.close(fd) } }

    private func transfer(_ base: UnsafeMutableRawPointer, _ total: Int, write: Bool) throws {
        var off = 0
        while off < total {
            if let ctx = tls {
                var k = 0; let st = tlsLock.withLock { write ? SSLWrite(ctx, base + off, total - off, &k) : SSLRead(ctx, base + off, total - off, &k) }
                off += k; if !write && k > 0 { continue }
                if st == errSSLWouldBlock { pollFD(fd, write ? POLLOUT : POLLIN) }
                else if !write && (st == errSSLClosedGraceful || st == errSSLClosedAbort) { throw InspectorError("The connection closed.") }
                else if st != noErr { throw InspectorError("\(write ? "SSLWrite" : "SSLRead") failed (OSStatus \(st)).") }
            } else {
                let r = write ? Darwin.write(fd, base + off, total - off) : Darwin.read(fd, base + off, total - off)
                if r > 0 { off += r } else if r == 0 && !write { throw InspectorError("The connection closed.") }
                else if r < 0 && errno != EINTR { throw InspectorError(errnoText) }
            }
        }
    }
    func readExactly(_ n: Int) throws -> Data {
        var out = Data(count: n); if n > 0 { try out.withUnsafeMutableBytes { try transfer($0.baseAddress!, n, write: false) } }; return out
    }
    func write(_ data: Data) throws {
        if !data.isEmpty { try data.withUnsafeBytes { try transfer(UnsafeMutableRawPointer(mutating: $0.baseAddress!), $0.count, write: true) } }
    }
    func readFrame() throws -> Data {
        let n = try readExactly(4).reduce(0) { $0 << 8 | Int($1) }
        guard n < 1 << 28 else { throw InspectorError("A frame is too long: \(n) bytes.") }
        return try readExactly(n)
    }
    func writeFrame(_ payload: Data) throws { try write(withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) } + payload) }

    func startTLS(identity: SecIdentity) throws {
        guard let c = SSLCreateContext(nil, .clientSide, .streamType) else { throw InspectorError("No TLS context.") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let readCb: SSLReadFunc = { conn, data, len in
            let fd = Unmanaged<FDStream>.fromOpaque(conn).takeUnretainedValue().fd, want = len.pointee
            while true {
                let r = Darwin.read(fd, data, want)
                if r > 0 { len.pointee = r; return r < want ? errSSLWouldBlock : noErr }
                if r < 0 && errno == EINTR { continue }
                len.pointee = 0; return r == 0 ? errSSLClosedGraceful : (errno == EAGAIN ? errSSLWouldBlock : errSSLClosedAbort)
            }
        }
        let writeCb: SSLWriteFunc = { conn, data, len in
            let fd = Unmanaged<FDStream>.fromOpaque(conn).takeUnretainedValue().fd, want = len.pointee; var off = 0
            while off < want {
                let r = Darwin.write(fd, data + off, want - off)
                if r > 0 { off += r } else if r < 0 && errno == EINTR { continue }
                else if r < 0 && errno == EAGAIN { pollFD(fd, POLLOUT, 1000) } else { len.pointee = off; return errSSLClosedAbort }
            }
            len.pointee = off; return noErr
        }
        for (st, what) in [
            (SSLSetIOFuncs(c, readCb, writeCb), "SSLSetIOFuncs"), (SSLSetConnection(c, Unmanaged.passUnretained(self).toOpaque()), "SSLSetConnection"),
            (SSLSetCertificate(c, [identity] as CFArray), "SSLSetCertificate"), (SSLSetProtocolVersionMin(c, .tlsProtocol1), "SSLSetProtocolVersionMin"),
            (SSLSetSessionOption(c, .breakOnServerAuth, true), "SSLSetSessionOption"),
        ] where st != noErr { throw InspectorError("\(what) failed (OSStatus \(st)).") }
        var r: OSStatus; repeat { r = SSLHandshake(c); if r == errSSLWouldBlock { pollFD(fd, POLLIN) } } while r == errSSLWouldBlock || r == -9841
        guard r == noErr else { throw InspectorError("The TLS handshake failed (OSStatus \(r)).") }
        tls = c
    }
}

// MARK: - usbmuxd and lockdown

struct MuxDevice: Hashable { let id: Int, serial: String, isUSB: Bool }

enum Usbmux {
    private static func setTimeout(_ s: FDStream, seconds: Int) throws {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        for opt in [SO_RCVTIMEO, SO_SNDTIMEO] where setsockopt(s.fd, SOL_SOCKET, opt, &tv, socklen_t(MemoryLayout.size(ofValue: tv))) != 0 {
            throw InspectorError("Cannot set the USB socket timeout.")
        }
    }
    private static func request(_ msg: [String: Any]) throws -> (stream: FDStream, reply: [String: Any]) {
        let s = try FDStream.unix("/var/run/usbmuxd"); try setTimeout(s, seconds: 5)
        let body = try plistData(msg.merging(["ClientVersionString": "mac-cu", "ProgName": "mac-cu"]) { $1 })
        try s.write([UInt32(16 + body.count), 1, 8, 1].map(\.littleEndian).withUnsafeBytes { Data($0) } + body)
        let len = Int(UInt32(littleEndian: try s.readExactly(16).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
        guard (16...16_777_216).contains(len) else { throw InspectorError("Invalid usbmuxd reply length.") }
        return (s, try plistDict(s.readExactly(len - 16)))
    }
    static func devices() throws -> [MuxDevice] {
        var bySerial: [String: MuxDevice] = [:]
        for d in try request(["MessageType": "ListDevices"]).reply.dicts("DeviceList") ?? [] {
            guard let p = d.dict("Properties"), let id = p.int("DeviceID"), let serial = p.str("SerialNumber") else { continue }
            let dev = MuxDevice(id: id, serial: serial, isUSB: p.str("ConnectionType") == "USB")
            if bySerial[serial] == nil || dev.isUSB { bySerial[serial] = dev }
        }
        return bySerial.values.sorted { $0.serial < $1.serial }
    }
    static func connectIfListening(_ dev: MuxDevice, port: UInt16) throws -> FDStream? {
        let (s, r) = try request(["MessageType": "Connect", "DeviceID": dev.id, "PortNumber": Int(port.byteSwapped)])
        if r.int("Number") == 3 { return nil }
        guard r.int("Number") == 0 else { throw InspectorError("The device refused port \(port) (usbmuxd code \(r["Number"] ?? "?")).") }
        try setTimeout(s, seconds: 0); return s
    }
    private static func connect(_ dev: MuxDevice, port: UInt16) throws -> FDStream {
        guard let s = try connectIfListening(dev, port: port) else { throw InspectorError("The device refused port \(port).") }; return s
    }
    static func openWebInspector(_ dev: MuxDevice) throws -> (stream: FDStream, name: String, version: String) {
        guard let data = try request(["MessageType": "ReadPairRecord", "PairRecordID": dev.serial]).reply["PairRecordData"] as? Data,
              let p = try? plistDict(data), let hostID = p.str("HostID"), let buid = p.str("SystemBUID"),
              let cert = p["HostCertificate"] as? Data, let key = p["HostPrivateKey"] as? Data else {
            throw InspectorError("The device is not paired with this Mac. Unlock it and choose Trust This Computer.")
        }
        let p12 = try runTool("/usr/bin/openssl", ["pkcs12", "-export", "-passout", "pass:x"], input: key + Data("\n".utf8) + cert)
        var items: CFArray?
        let st = SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: "x", kSecImportToMemoryOnly as String: true] as CFDictionary, &items)
        guard st == errSecSuccess, let id = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String] else {
            throw InspectorError("The pair certificate did not import as a SecIdentity (OSStatus \(st)).")
        }
        let identity = id as! SecIdentity, s = try connect(dev, port: 62078); defer { s.close() }
        func rpc(_ req: [String: Any]) throws -> [String: Any] {
            try s.writeFrame(plistData(req.merging(["Label": "mac-cu"]) { $1 }))
            let d = try plistDict(s.readFrame()); if let e = d.str("Error") { throw InspectorError("lockdown \(req["Request"] ?? ""): \(e)") }; return d
        }
        _ = try rpc(["Request": "QueryType"])
        if try rpc(["Request": "StartSession", "HostID": hostID, "SystemBUID": buid]).bool("EnableSessionSSL") == true { try s.startTLS(identity: identity) }
        let values = try rpc(["Request": "GetValue"]).dict("Value") ?? [:], svc = try rpc(["Request": "StartService", "Service": "com.apple.webinspector"])
        guard let port = svc.int("Port") else { throw InspectorError("No port for the webinspector service.") }
        let conn = try connect(dev, port: UInt16(port)); if svc.bool("EnableServiceSSL") == true { try conn.startTLS(identity: identity) }
        return (conn, values.str("DeviceName") ?? dev.serial, values.str("ProductVersion") ?? "")
    }
}

// MARK: - Remote Web Inspector protocol and page session

private struct WebPage { let id: Int; var title, url, type: String; var inUse: Bool }
private struct WebApp { let id: String; var name, bundleID: String; var isProxy, isActive: Bool; var pages: [WebPage]? }

private final class RWIClient {
    let connID = UUID().uuidString
    private let stream: FDStream, writeLock = NSLock(), cond = NSCondition()
    private var apps: [String: WebApp] = [:], partial: [String: Data] = [:], replies: [Int: (result: [String: Any], error: String?)] = [:]
    private var gotAppList = false, closed = false, lastActivity = Date(), enabledDomains: [String] = []
    private var pageApp: String?, pageID = 0, sender = "", targetID: String?, nextID = 0
    private static let outerBase = 1_000_000
    var onEvent: ((String, [String: Any]) -> Void)?

    init(stream: FDStream) {
        self.stream = stream
        Thread.detachNewThread { [self] in
            while autoreleasepool(invoking: {
                guard let m = try? plistDict(stream.readFrame()) else { return false }
                if let sel = m.str("__selector") { handle(sel, m.dict("__argument") ?? [:]) }; return true
            }) {}
            cond.withLock { closed = true; cond.broadcast() }
        }
        send("_rpc_reportIdentifier:"); send("_rpc_getConnectedApplications:")
    }
    func close() { stream.close() }
    private func send(_ sel: String, _ args: [String: Any] = [:]) {
        let payload = args.merging(["WIRConnectionIdentifierKey": connID]) { old, _ in old }
        if let body = try? plistData(["__selector": sel, "__argument": payload], .binary) { writeLock.withLock { try? stream.writeFrame(body) } }
    }
    private func sendPage(_ sel: String, _ extra: [String: Any] = [:]) {
        send(sel, ["WIRApplicationIdentifierKey": pageApp ?? "", "WIRPageIdentifierKey": pageID, "WIRSenderKey": sender].merging(extra) { $1 })
    }
    private func requestListing(_ a: WebApp) { if !a.isProxy { send("_rpc_forwardGetListing:", ["WIRApplicationIdentifierKey": a.id]) } }
    private static func parseApp(_ d: [String: Any]) -> WebApp? {
        guard let id = d.str("WIRApplicationIdentifierKey") else { return nil }
        return WebApp(id: id, name: d.str("WIRApplicationNameKey") ?? id, bundleID: d.str("WIRApplicationBundleIdentifierKey") ?? "",
                      isProxy: d.bool("WIRIsApplicationProxyKey") ?? false, isActive: (d.int("WIRIsApplicationActiveKey") ?? 2) >= 2, pages: nil)
    }

    private func handle(_ sel: String, _ args: [String: Any]) {
        dlog("← \(sel)")
        let appID = args.str("WIRApplicationIdentifierKey")
        switch sel {
        case "_rpc_reportConnectedApplicationList:":
            let list = (args["WIRApplicationDictionaryKey"] as? [String: [String: Any]] ?? [:]).values.compactMap(Self.parseApp)
            cond.withLock { apps = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) }); gotAppList = true }
            list.forEach(requestListing)
        case "_rpc_applicationConnected:", "_rpc_applicationUpdated:":
            guard var a = Self.parseApp(args) else { break }
            cond.withLock { a.pages = apps[a.id]?.pages; apps[a.id] = a }
            if sel == "_rpc_applicationConnected:" { requestListing(a) }
        case "_rpc_applicationDisconnected:": if let appID { cond.withLock { apps[appID] = nil } }
        case "_rpc_applicationSentListing:":
            guard let appID else { break }
            let pages = (args["WIRListingKey"] as? [String: [String: Any]] ?? [:]).values.compactMap { d -> WebPage? in
                guard let pid = d.int("WIRPageIdentifierKey") else { return nil }
                return WebPage(id: pid, title: d.str("WIRTitleKey") ?? "", url: d.str("WIRURLKey") ?? "",
                               type: d.str("WIRTypeKey") ?? "", inUse: d["WIRConnectionIdentifierKey"] != nil)
            }.sorted { $0.id < $1.id }
            cond.withLock { apps[appID]?.pages = pages }
        case "_rpc_applicationSentData:":
            guard let appID else { break }
            var data = args["WIRMessageDataKey"] as? Data
            if let part = args["WIRPartialMessageKey"] as? Data { partial[appID, default: Data()].append(part) }
            else if let fin = args["WIRFinalMessageKey"] as? Data { data = (partial.removeValue(forKey: appID) ?? Data()) + fin }
            let (wantApp, wantSender) = cond.withLock { (pageApp, sender) }
            if let data, appID == wantApp, args.str("WIRDestinationKey").map({ $0 == wantSender }) ?? true,
               let text = String(data: data, encoding: .utf8) { receivePage(text) }
        default: break
        }
        cond.withLock { lastActivity = Date(); cond.broadcast() }
    }

    func waitForListings(timeout: TimeInterval, quiet: TimeInterval = 1.0) -> [WebApp] {
        let deadline = Date().addingTimeInterval(timeout)
        return cond.withLock {
            while !closed {
                let until = gotAppList ? min(deadline, lastActivity.addingTimeInterval(quiet)) : deadline
                if Date() >= until { break }; _ = cond.wait(until: until)
            }
            return apps.values.sorted { $0.id < $1.id }
        }
    }
    func openPage(appID: String, pageID: Int) {
        cond.withLock { pageApp = appID; self.pageID = pageID; sender = UUID().uuidString }
        sendPage("_rpc_forwardSocketSetup:", ["WIRAutomaticallyPause": false])
        let end = Date().addingTimeInterval(2)
        cond.withLock { while targetID == nil && !closed && Date() < end { _ = cond.wait(until: end) } }
    }
    func closePage() { sendPage("_rpc_forwardDidClose:"); cond.withLock { pageApp = nil } }
    private func rawSend(_ obj: [String: Any]) {
        guard let d = encodeJSON(obj) else { return }
        dlog("→ \(String(decoding: d, as: UTF8.self).prefix(300))"); sendPage("_rpc_forwardSocketData:", ["WIRSocketDataKey": d])
    }
    private func targetCmd(_ method: String, _ tid: String, id: Int, message: String? = nil) {
        rawSend(["id": id, "method": method, "params": message.map { ["targetId": tid, "message": $0] } ?? ["targetId": tid]])
    }

    @discardableResult
    func command(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval? = nil) throws -> [String: Any] {
        let limit = timeout ?? 15
        let (id, tid): (Int, String?) = cond.withLock {
            nextID += 1; if method.hasSuffix(".enable") { enabledDomains.append(String(method.dropLast(".enable".count))) }; return (nextID, targetID)
        }
        let msg: [String: Any] = params.isEmpty ? ["id": id, "method": method] : ["id": id, "method": method, "params": params]
        if let tid {
            targetCmd("Target.sendMessageToTarget", tid, id: id + Self.outerBase,
                      message: String(decoding: try JSONSerialization.data(withJSONObject: msg), as: UTF8.self))
        } else { rawSend(msg) }
        let deadline = Date().addingTimeInterval(limit)
        return try cond.withLock {
            defer { replies[id] = nil }
            while replies[id] == nil {
                guard Date() < deadline else {
                    throw InspectorError("No answer to \(method) in \(Int(limit)) seconds. The app can be in the background, or the web view is not on the screen (about:blank, for example), so the page does not run.")
                }
                _ = cond.wait(until: deadline)
            }
            if let e = replies[id]!.error { throw InspectorError("\(method): \(e)") }
            return replies[id]!.result
        }
    }
    func evaluate(_ expr: String, byValue: Bool = true, timeout: TimeInterval?) throws -> [String: Any] {
        try command("Runtime.evaluate", ["expression": expr, "returnByValue": byValue, "includeCommandLineAPI": true], timeout: timeout)
    }
    func collect(domain: String, _ args: [String: Any], timeout: TimeInterval?, format: @escaping (String, [String: Any]) -> String?) throws -> [String] {
        let lock = NSLock(); var lines: [String] = []
        onEvent = { m, p in if let line = format(m, p) { lock.withLock { lines.append(line) } } }
        let noCache = args.bool("no_cache") ?? false
        try command("\(domain).enable", timeout: timeout)
        if noCache {
            if domain != "Network" { try command("Network.enable", timeout: timeout) }
            try command("Network.setResourceCachingDisabled", ["disabled": true], timeout: timeout)
        }
        if let url = args.str("url") { _ = try evaluate("window.location.href = \(jsString(url))", timeout: timeout) }
        else if args.bool("reload") == true { try command("Page.reload", timeout: timeout) }
        Thread.sleep(forTimeInterval: min(max(args.dbl("seconds") ?? 5, 0.5), 60))
        if noCache { _ = try? command("Network.setResourceCachingDisabled", ["disabled": false], timeout: 3) }
        onEvent = nil; return lock.withLock { lines }
    }
    private func receivePage(_ text: String) {
        dlog("← \(text.prefix(300))"); guard let m = parseJSONDict(Data(text.utf8)) else { return }
        if let method = m.str("method") {
            let p = m.dict("params") ?? [:]
            switch method {
            case "Target.targetCreated":
                let info = p.dict("targetInfo") ?? [:]; guard info.str("type") == "page", let id = info.str("targetId") else { break }
                let prov = info.bool("isProvisional") == true
                if prov {
                    for (i, d) in cond.withLock({ enabledDomains }).enumerated() {
                        targetCmd("Target.sendMessageToTarget", id, id: 950_000 + i, message: "{\"id\":\(900_000 + i),\"method\":\"\(d).enable\"}")
                    }
                } else { cond.withLock { targetID = id; cond.broadcast() } }
                if info.bool("isPaused") == true { targetCmd("Target.resume", id, id: prov ? 999_998 : 999_999) }
            case "Target.didCommitProvisionalTarget": cond.withLock { targetID = p.str("newTargetId") }
            case "Target.dispatchMessageFromTarget": if let inner = p.str("message") { receivePage(inner) }
            case "Target.targetDestroyed": break
            default: onEvent?(method, p)
            }
        } else if let id = m.int("id") {
            let isOuter = id >= Self.outerBase, err = m.dict("error")?.str("message")
            guard !isOuter || err != nil else { return }
            cond.withLock { replies[isOuter ? id - Self.outerBase : id] = (m.dict("result") ?? [:], err); cond.broadcast() }
        }
    }
}

// MARK: - Discovery, redaction and tool

private struct Connection { let id, kind: String; var name, version: String; var client: RWIClient?, apps: [WebApp] = [], error: String? }
private struct Candidate { let conn: Connection, app: WebApp, page: WebPage; var ref: String { "\(conn.id)/\(app.id)/\(page.id)" } }

private func discoverConnections(device: String?, timeout: TimeInterval = 3) -> [Connection] {
    var simFound: [(udid: String, socket: String)] = [], pid = ""
    for line in String(decoding: (try? runTool("/usr/sbin/lsof", ["-aUc", "launchd_sim", "-F", "pn"])) ?? Data(), as: UTF8.self).split(separator: "\n") {
        if line.hasPrefix("p") { pid = String(line.dropFirst()) }
        else if line.hasPrefix("n"), line.hasSuffix("com.apple.webinspectord_sim.socket"),
                let cmd = try? runTool("/bin/ps", ["-p", pid, "-o", "command="]),
                let m = String(decoding: cmd, as: UTF8.self).firstMatch(of: #/Devices/([0-9A-Fa-f-]{36})//#),
                !simFound.contains(where: { $0.udid == String(m.1).uppercased() }) {
            simFound.append((String(m.1).uppercased(), String(line.dropFirst())))
        }
    }
    var names: [String: (String, String)] = [:]
    if !simFound.isEmpty, let data = try? runTool("/usr/bin/xcrun", ["simctl", "list", "-j", "devices"]),
       let byRT = parseJSONDict(data)?["devices"] as? [String: [[String: Any]]] {
        for (rt, list) in byRT {
            let parts = (rt.split(separator: ".").last ?? "").split(separator: "-"), ver = parts.count > 1 ? parts.dropFirst().joined(separator: ".") : ""
            for d in list { if let u = d.str("udid"), let n = d.str("name") { names[u.uppercased()] = (n, ver) } }
        }
    }
    let eps: [(id: String, name: String, kind: String, version: String, open: () throws -> (FDStream, String?, String?))] =
        simFound.map { f in (f.udid, names[f.udid]?.0 ?? f.udid, "simulator", names[f.udid]?.1 ?? "", { (try FDStream.unix(f.socket), nil, nil) }) }
            .filter { ep in device.map { ep.id.lowercased().contains($0) || ep.name.lowercased().contains($0) } ?? true }
        + ((try? Usbmux.devices()) ?? []).map { dev in (dev.serial, dev.serial, "device", "", { let r = try Usbmux.openWebInspector(dev); return (r.stream, r.name, r.version) }) }
    var results = [Connection?](repeating: nil, count: eps.count); let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: eps.count) { i in
        let ep = eps[i]; var c = Connection(id: ep.id, kind: ep.kind, name: ep.name, version: ep.version)
        do {
            let (stream, name, version) = try ep.open()
            c.name = name ?? c.name; c.version = version ?? c.version
            let client = RWIClient(stream: stream); c.client = client
            c.apps = client.waitForListings(timeout: ep.kind == "simulator" ? max(timeout, 12) : timeout)
        } catch { c.error = "\(error)" }
        lock.withLock { results[i] = c }
    }
    return results.compactMap { $0 }
}

private let sensitiveHeaders: Set<String> = ["ka-tgt", "authorization", "proxy-authorization", "cbt-token", "x-ka-auth", "set-cookie"]
private func redactHeader(_ name: String, _ value: Any) -> String {
    let v = "\(value)", n = name.lowercased()
    if n == "cookie" { return "<\(v.split(separator: ";").map { $0.split(separator: "=").first?.trimmingCharacters(in: .whitespaces) ?? "" }.joined(separator: ", "))>" }
    if n == "location" || n == "referer" { return redactURL(v) }
    return sensitiveHeaders.contains(n) ? "<\(v.count) characters hidden>" : v
}
private func redactURL(_ url: Any?) -> String {
    "\(url ?? "")".replacing(#/(?i)([?&](?:token|tgt|ka_tgt|access_token|refresh_token|code|ticket)=)[^&#]+/#) { "\($0.1)<hidden>" }
}
private func pageLabel(_ c: Candidate) -> String {
    "\(c.ref) \(c.page.type.replacingOccurrences(of: "WIRType", with: "")) \"\(c.page.title)\" \(redactURL(c.page.url))"
}

private func withWebPage<T>(_ args: [String: Any], _ body: (RWIClient, Candidate) throws -> T) throws -> T {
    let device = args.str("device")?.lowercased(), app = args.str("app")?.lowercased()
    let conns = discoverConnections(device: device); defer { conns.forEach { $0.client?.close() } }
    var c = conns.flatMap { cn in cn.apps.flatMap { a in (a.pages ?? []).map { Candidate(conn: cn, app: a, page: $0) } } }
    if let d = device { c = c.filter { $0.conn.id.lowercased().contains(d) || $0.conn.name.lowercased().contains(d) } }
    if let a = app { c = c.filter { [$0.app.name, $0.app.bundleID, $0.app.id].contains { $0.lowercased().contains(a) } } }
    if let p = args.str("page") {
        let exact = c.filter { $0.ref == p }
        c = exact.isEmpty ? c.filter { $0.page.title.localizedCaseInsensitiveContains(p) || $0.page.url.localizedCaseInsensitiveContains(p) } : exact
    }
    guard let pick = c.first else {
        let errs = conns.compactMap { $0.error }
        throw ToolError("No page matches. \(errs.isEmpty ? "Use the list action to see the pages." : "Connection errors: " + errs.joined(separator: "; "))")
    }
    guard c.count == 1 else { throw ToolError("\(c.count) pages match. Give one ref from this list in page:\n" + c.map { "  " + pageLabel($0) }.joined(separator: "\n")) }
    try approve(pick.app.name, bundleID: pick.app.bundleID.isEmpty ? nil : pick.app.bundleID)
    let client = pick.conn.client!; client.openPage(appID: pick.app.id, pageID: pick.page.id)
    defer { client.closePage(); Thread.sleep(forTimeInterval: 0.1) }
    return try body(client, pick)
}

func webInspectorTool(_ args: [String: Any]) throws -> [String: Any] {
    let action = args.str("action") ?? "", timeout = args.dbl("timeout")
    func text(_ v: String) -> [String: Any] { textResult(v.count > 40_000 ? String(v.prefix(40_000)) + "\n… (\(v.count - 40_000) more characters)" : v) }
    func onPage(_ body: (RWIClient, Candidate) throws -> String) throws -> [String: Any] { text(try withWebPage(args, body)) }
    func req(_ key: String, _ msg: String) throws -> String { guard let v = args.str(key), !v.isEmpty else { throw ToolError(msg) }; return v }

    switch action {
    case "list":
        let conns = discoverConnections(device: args.str("device")?.lowercased()); defer { conns.forEach { $0.client?.close() } }
        if conns.isEmpty { return text("No simulator or device to inspect: boot a simulator, or connect a trusted device with USB.") }
        return text(conns.flatMap { c -> [String] in
            let hdr = "[\(c.kind)] \(c.name) \(c.version.isEmpty ? "" : "(iOS \(c.version)) ")\(c.id)"
            if let e = c.error { return [hdr, "  error: \(e)"] }
            let shown = c.apps.filter { !($0.pages ?? []).isEmpty }
            if shown.isEmpty { return [hdr, "  No pages."] }
            return [hdr] + shown.flatMap { a in
                ["  \(a.name) \(a.bundleID) \(a.id)\(a.isActive ? "" : " [background: may stop responding]")"] +
                (a.pages ?? []).map { "    \(pageLabel(Candidate(conn: c, app: a, page: $0)))\($0.inUse ? " [inspector attached]" : "")" }
            }
        }.joined(separator: "\n"))
    case "eval":
        let code = try req("code", "eval needs code."), awaiting = args.bool("await") == true
        return try onPage { s, _ in
            var r = try s.evaluate(code, byValue: !awaiting, timeout: timeout)
            if awaiting, let res = r.dict("result"), res.str("className") == "Promise", let oid = res.str("objectId") {
                r = try s.command("Runtime.awaitPromise", ["promiseObjectId": oid, "returnByValue": true], timeout: max(timeout ?? 60, 60))
            }
            let res = r.dict("result") ?? [:]
            if r.bool("wasThrown") == true { throw ToolError("The JavaScript threw: \(res["description"] ?? res["value"] ?? "")") }
            return res["value"].map(json) ?? (res.str("type") == "undefined" ? "undefined" : "\(res["description"] ?? json(res))")
        }
    case "navigate":
        let url = try req("url", "navigate needs url.")
        return try onPage { s, c in _ = try s.evaluate("window.location.href = \(jsString(url))", timeout: timeout); return "Went from \(redactURL(c.page.url)) to \(redactURL(url))." }
    case "reload": return try onPage { s, c in try s.command("Page.reload", timeout: timeout); return "Reloaded \(redactURL(c.page.url))." }
    case "screenshot":
        return try withWebPage(args) { s, c in
            let dims = try s.evaluate("[innerWidth, innerHeight]", timeout: timeout).dict("result")?["value"] as? [Double] ?? [0, 0]
            let r = try s.command("Page.snapshotRect", ["x": 0, "y": 0, "width": dims[0], "height": dims[1], "coordinateSystem": "Viewport"], timeout: timeout)
            guard let url = r.str("dataURL"), let comma = url.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(url[url.index(after: comma)...])),
                  let img = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil), dims[0] > 0, dims[1] > 0
            else { throw ToolError("The page gave no picture.") }
            return ["content": [
                ["type": "text", "text": "Viewport of \"\(c.page.title)\": \(Int(dims[0]))×\(Int(dims[1])) CSS pixels, one pixel of the picture each."],
                ["type": "image", "data": try jpegBase64(img, size: CGSize(width: dims[0], height: dims[1])), "mimeType": "image/jpeg"],
            ]]
        }
    case "console":
        return try onPage { s, _ in
            let lines = try s.collect(domain: "Console", args, timeout: timeout) { m, p in
                guard m == "Console.messageAdded", let msg = p.dict("message") else { return nil }
                return "\(msg["level"] ?? "log"): \(msg["text"] ?? "")\(msg.str("url").map { " (\(redactURL($0)):\(msg["line"] ?? 0))" } ?? "")"
            }
            return lines.isEmpty ? "No messages." : lines.joined(separator: "\n")
        }
    case "network":
        let wantHeaders = args.bool("headers") ?? false, wantBodies = args.bool("bodies") ?? false
        return try onPage { s, _ in
            let lock = NSLock(); var urls: [String: String] = [:], bodyIDs: [String] = []
            func hdrs(_ mark: String, _ h: [String: Any]?) -> String {
                wantHeaders ? (h?.keys.sorted().map { "\n  \(mark) \($0): \(redactHeader($0, h![$0]!))" }.joined() ?? "") : ""
            }
            var lines = try s.collect(domain: "Network", args, timeout: timeout) { method, p in
                let rid = p.str("requestId") ?? ""
                switch method {
                case "Network.requestWillBeSent":
                    let r = p.dict("request") ?? [:], rh = r.dict("headers")
                    let redir = p.dict("redirectResponse").map { rr in
                        let loc = rr.dict("headers")?.first { $0.key.lowercased() == "location" }?.value
                        return "↪ \(rr["status"] ?? "") \(redactURL(rr["url"])) → \(redactURL(loc))\(hdrs("<", rr.dict("headers")))\n"
                    } ?? ""
                    lock.withLock { urls[rid] = r.str("url") ?? "" }
                    let tgt = rh?.keys.contains { $0.lowercased() == "ka-tgt" } == true ? " +KA-TGT" : ""
                    return "\(redir)→ \(r["method"] ?? "") \(redactURL(r["url"])) [\(p["type"] ?? "")]\(tgt)\(hdrs(">", rh))"
                case "Network.responseReceived":
                    let r = p.dict("response") ?? [:]
                    if wantBodies, ["XHR", "Fetch"].contains(p.str("type") ?? "") { lock.withLock { bodyIDs.append(rid) } }
                    return "← \(r["status"] ?? "") \(redactURL(r["url"])) [\(r["mimeType"] ?? ""),\(r["source"] ?? "?")]\(hdrs("<", r.dict("headers")))"
                case "Network.loadingFailed": return "✗ \(p["errorText"] ?? "") \(redactURL(lock.withLock { urls[rid] ?? rid }))"
                default: return nil
                }
            }
            let (ids, known) = lock.withLock { (bodyIDs, urls) }
            for id in ids {
                guard let r = try? s.command("Network.getResponseBody", ["requestId": id], timeout: 5), let body = r.str("body") else { continue }
                let shown = r.bool("base64Encoded") == true ? "<base64, \(body.count) characters>" : String(body.prefix(500)).replacingOccurrences(of: "\n", with: " ")
                lines.append("body \(redactURL(known[id] ?? id))\n  \(shown)")
            }
            return lines.isEmpty ? "No requests." : lines.joined(separator: "\n")
        }
    case "cookies":
        let filter = args.str("name")?.lowercased(), wantValues = args.bool("values") ?? false
        return try onPage { s, _ in
            let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let lines = (try s.command("Page.getCookies", timeout: timeout).dicts("cookies") ?? [])
                .filter { c in filter.map { (c.str("name") ?? "").lowercased().contains($0) } ?? true }
                .sorted { "\($0["domain"] ?? "") \($0["name"] ?? "")" < "\($1["domain"] ?? "") \($1["name"] ?? "")" }
                .map { c -> String in
                    let flags = [c.bool("httpOnly") == true ? "HttpOnly" : nil, c.bool("secure") == true ? "Secure" : nil,
                                 c.str("sameSite").flatMap { $0 == "None" ? nil : "SameSite=\($0)" }].compactMap { $0 }
                    let exp = c.bool("session") == true ? "session" : c.dbl("expires").map { fmt.string(from: Date(timeIntervalSince1970: $0 / 1000)) } ?? "?"
                    let val = c.str("value") ?? "", f = flags.isEmpty ? "-" : flags.joined(separator: ",")
                    return "\(c["name"] ?? "")  \(c["domain"] ?? "")\(c["path"] ?? "")  \(f)  expires=\(exp)  value=\(wantValues ? val : "<\(val.count) characters>")"
                }
            return lines.isEmpty ? "(no cookie)" : lines.joined(separator: "\n")
        }
    case "watch":
        let domain = try req("domain", "watch needs domain, for example \"DOM\" or \"Page\".")
        return try onPage { s, _ in
            let lines = try s.collect(domain: domain, args, timeout: timeout) { m, p in
                String(decoding: (try? JSONSerialization.data(withJSONObject: ["method": m, "params": p], options: [.withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
            }
            return lines.isEmpty ? "(no \(domain) event)" : lines.joined(separator: "\n")
        }
    case "send":
        let method = try req("method", "send needs method, for example \"DOM.getDocument\".")
        return try onPage { s, _ in json(try s.command(method, args.dict("params") ?? [:], timeout: timeout)) }
    default: throw ToolError("Unknown webinspector action \"\(action)\".")
    }
}
