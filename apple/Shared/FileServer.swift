import CryptoKit
import Foundation
import Network
import QuickLookThumbnailing
import ImageIO
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct SharedRoot: Hashable {
    let id: String
    let name: String
    let url: URL
    var readOnly = false
}

/// Serves this device's shared folders to other LocalFiles devices over TLS (docs/PROTOCOL.md).
final class FileServer {
    private struct Session { let clientName: String; let address: String; let clientId: String; let viaDevice: Bool; var lastSeen = Date() }
    struct ActiveClient: Hashable { let clientId: String; let name: String; let address: String }
    /// A file another device is downloading from here (all its parallel range requests together).
    struct Outgoing: Hashable {
        let key: String
        let name: String
        let clientName: String
        let size: Int64
        var sent: Int64 = 0
        var streams = 0
        var updated = Date()
        var finished: Bool { streams == 0 && sent >= size }
    }

    final class UploadSession {
        let id: String, rootId: String, dir: URL, name: String, temp: URL, size: Int64
        let mtime: Int64?, overwrite: Bool
        var offset: Int64 = 0
        var touched = Date()
        var busy = false
        var clientName = ""
        init(id: String, rootId: String, dir: URL, name: String, temp: URL, size: Int64, mtime: Int64?, overwrite: Bool) {
            self.id = id; self.rootId = rootId; self.dir = dir; self.name = name; self.temp = temp
            self.size = size; self.mtime = mtime; self.overwrite = overwrite
        }
    }

    static let smallUploadLimit: Int64 = 8 << 20
    static let maxChunk: Int64 = 64 << 20

    let deviceId: String
    let fingerprint: String
    private let identity: SecIdentity
    private let lock = NSLock()
    private var _deviceName: String
    private var _pin: String
    private var _roots: [SharedRoot]
    private var _trusted: [TrustedDevice] = []
    private var _clipboardEnabled = false
    private var nonces: [String: Date] = [:]
    private var sessions: [String: Session] = [:]
    private var failures: [String: Int] = [:]
    private var lockedUntil: [String: Date] = [:]
    private var uploads: [String: UploadSession] = [:]
    private var outgoing: [String: Outgoing] = [:]
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private let queue = DispatchQueue(label: "localfiles.server")

    /// Called (on a background queue) with things the host may want to show.
    var onActivity: ((String) -> Void)?
    /// Called (on a background queue) with each file another device sent here, after it is saved.
    var onReceived: ((_ clientName: String, _ file: URL) -> Void)?
    /// Called (on a background queue) when the listener's state changes.
    var onStateChange: ((Bool, String?) -> Void)?
    /// Called (on a background queue) when the trusted-device list changes; save `trustedDevices`.
    var onTrustedChange: (() -> Void)?
    /// Clipboard sharing (section 11). Read returns nil when the clipboard can't be read right now.
    var clipboardRead: (() -> String?)?
    var clipboardWrite: ((String) -> Bool)?
    var uploadTempDir = FileManager.default.temporaryDirectory.appendingPathComponent("LocalFiles-uploads", isDirectory: true)
    private(set) var port: UInt16 = 0

    init(deviceId: String, deviceName: String, pin: String, roots: [SharedRoot], identity: SecIdentity, fingerprint: String) {
        self.deviceId = deviceId
        self.identity = identity
        self.fingerprint = fingerprint
        _deviceName = deviceName
        _pin = pin
        _roots = roots
    }

    private func locked<T>(_ f: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try f() }

    var deviceName: String {
        get { locked { _deviceName } }
        set {
            locked { _deviceName = newValue }
            listener?.service = makeService()
        }
    }
    var pin: String {
        get { locked { _pin } }
        set { locked { if newValue != _pin { _pin = newValue; sessions = sessions.filter { $0.value.viaDevice } } } }
    }
    var roots: [SharedRoot] {
        get { locked { _roots } }
        set { locked { _roots = newValue } }
    }
    var clipboardEnabled: Bool {
        get { locked { _clipboardEnabled } }
        set { locked { _clipboardEnabled = newValue } }
    }
    var trustedDevices: [TrustedDevice] {
        get { locked { _trusted } }
        set { locked { _trusted = newValue } }
    }
    /// Devices that made a signed-in request recently (connected apps check in every ~15 s).
    func activeClients(within: TimeInterval = 45) -> [ActiveClient] {
        let since = Date().addingTimeInterval(-within)
        return locked {
            var seen = Set<String>()
            var out: [ActiveClient] = []
            for s in sessions.values.sorted(by: { $0.lastSeen > $1.lastSeen }) where s.lastSeen >= since {
                let key = s.clientId.isEmpty ? s.clientName + "@" + s.address : s.clientId
                if seen.insert(key).inserted { out.append(ActiveClient(clientId: s.clientId, name: s.clientName, address: s.address)) }
            }
            return out
        }
    }

    var connectedClients: [String] { activeClients().map { "\($0.name) (\($0.address))" } }

    // MARK: files being downloaded from here

    /// What other devices are downloading from here now, and what they finished in the last few minutes.
    func outgoingSnapshot() -> [Outgoing] {
        locked {
            let old = Date().addingTimeInterval(-600)
            outgoing = outgoing.filter { $0.value.streams > 0 || $0.value.updated > old }
            return Array(outgoing.values)
        }
    }

    /// Whether another device is downloading from here right now.
    var serving: Bool { locked { outgoing.values.contains { $0.streams > 0 } } }

    /// A file another device is sending here (resumable uploads), for the Transfers list.
    struct Incoming { let id: String; let name: String; let clientName: String; let size: Int64; let offset: Int64; let active: Bool }

    func incomingSnapshot() -> [Incoming] {
        locked {
            uploads.values.map { u in
                Incoming(id: u.id, name: u.name, clientName: u.clientName, size: u.size, offset: u.offset,
                         active: u.busy || Date().timeIntervalSince(u.touched) < 30)
            }
        }
    }

    func serveBegan(_ key: String, name: String, clientName: String, size: Int64) {
        locked {
            if var o = outgoing[key], !(o.streams == 0 && o.sent >= o.size) {
                o.streams += 1
                o.updated = Date()
                outgoing[key] = o
            } else {
                outgoing[key] = Outgoing(key: key, name: name, clientName: clientName, size: size, streams: 1)
            }
        }
    }

    func serveSent(_ key: String, _ n: Int) {
        locked {
            guard var o = outgoing[key] else { return }
            o.sent = min(o.size, o.sent + Int64(n))
            o.updated = Date()
            outgoing[key] = o
        }
    }

    func serveEnded(_ key: String) {
        locked {
            guard var o = outgoing[key] else { return }
            o.streams = max(0, o.streams - 1)
            o.updated = Date()
            outgoing[key] = o
        }
    }

    func removeTrusted(_ clientId: String) {
        locked {
            _trusted.removeAll { $0.clientId == clientId }
            sessions = sessions.filter { !($0.value.viaDevice && $0.value.clientId == clientId) }
        }
        onTrustedChange?()
    }

    private func makeService() -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["id"] = deviceId
        txt["fp"] = fingerprint
        txt["v"] = String(LFProtocol.version)
        let name = deviceName.replacingOccurrences(of: ".", with: " ")
        return NWListener.Service(name: name, type: LFProtocol.serviceType, domain: nil, txtRecord: txt)
    }

    // MARK: lifecycle

    /// Starts listening with TLS (and announcing over Bonjour). Falls back to any free port if the default is taken.
    func start(port: UInt16 = LFProtocol.defaultPort) {
        stop()
        let tls = NWProtocolTLS.Options()
        guard let secId = sec_identity_create(identity) else {
            onStateChange?(false, "Could not load this device's certificate")
            return
        }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secId)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)
        params.allowLocalEndpointReuse = true
        let l: NWListener
        do {
            l = port == 0 ? try NWListener(using: params) : try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        } catch {
            onStateChange?(false, error.localizedDescription)
            return
        }
        l.service = makeService()
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l else { return }
            switch state {
            case .ready:
                self.port = l.port?.rawValue ?? 0
                self.onStateChange?(true, nil)
            case let .failed(err):
                if port != 0, case let .posix(code) = err, code == .EADDRINUSE {
                    self.start(port: 0)
                } else {
                    self.listener = nil
                    self.onStateChange?(false, err.localizedDescription)
                }
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        let conns = locked { () -> [HTTPConnection] in
            let c = Array(connections.values)
            connections.removeAll()
            sessions.removeAll()
            return c
        }
        conns.forEach { $0.close() }
    }

    var running: Bool { listener != nil }

    private func accept(_ c: NWConnection) {
        let h = HTTPConnection(c, server: self)
        let key = ObjectIdentifier(h)
        locked { connections[key] = h }
        h.onClose = { [weak self] in self?.locked { _ = self?.connections.removeValue(forKey: key) } }
        h.start()
    }

    private func log(_ m: String) { onActivity?(m) }

    private var features: [String] { ["resume", "manifest", "delete", "clipboard", "thumb"] }

    // MARK: routing

    func route(_ req: HTTPRequest, body: Data) throws -> HTTPResponse {
        switch (req.method, req.path) {
        case ("GET", "/api/info"):
            return .json(200, ["app": LFProtocol.appId, "protocol": LFProtocol.version, "id": deviceId,
                               "name": deviceName, "platform": LFProtocol.platform, "fingerprint": fingerprint,
                               "features": features])
        case ("GET", "/api/challenge"):
            return try challenge()
        case ("POST", "/api/auth"):
            return try auth(req, body: body)
        case ("POST", "/api/auth/device"):
            return try authDevice(req, body: body)
        default: break
        }
        let session = try authorize(req)
        switch (req.method, req.path) {
        case ("GET", "/api/roots"):
            return .json(200, ["roots": roots.map { ["id": $0.id, "name": $0.name, "readOnly": $0.readOnly] }, "clipboard": clipboardEnabled])
        case ("GET", "/api/list"):
            return try list(req)
        case ("GET", "/api/search"):
            return try search(req)
        case ("GET", "/api/manifest"):
            return try manifest(req)
        case ("GET", "/api/file"), ("HEAD", "/api/file"):
            return try download(req, session)
        case ("GET", "/api/thumb"):
            return try thumb(req)
        case ("POST", "/api/upload/start"):
            return try uploadStart(body, session)
        case ("GET", "/api/upload/status"):
            guard let u = locked({ uploads[req.q("id")] }) else { throw HTTPError(404, "Upload not found") }
            return .json(200, ["offset": u.offset, "size": u.size])
        case ("POST", "/api/mkdir"):
            return try mkdir(req)
        case ("POST", "/api/delete"):
            return try delete(req, session)
        case ("GET", "/api/clipboard"):
            return try clipboardGet()
        case ("POST", "/api/clipboard"):
            return try clipboardSet(body, session)
        case ("POST", "/api/logout"):
            locked { sessions = sessions.filter { $0.value.address != session.address || $0.value.clientName != session.clientName } }
            return .json(200, ["ok": true])
        default:
            throw HTTPError(404, "Not found")
        }
    }

    // MARK: auth

    static func randomToken(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
        return Data(b).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    static func hmacHex(key: String, _ msg: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: Data(key.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func pinProof(pin: String, nonce: String, fingerprint: String) -> String {
        hmacHex(key: pin, "lf2|\(nonce)|\(fingerprint)")
    }

    static func deviceProof(deviceKey: String, nonce: String, fingerprint: String) -> String {
        hmacHex(key: deviceKey, "lf2-device|\(nonce)|\(fingerprint)")
    }

    private static func sameText(_ a: String, _ b: String) -> Bool {
        var diff = UInt8(a.utf8.count == b.utf8.count ? 0 : 1)
        for (x, y) in zip(a.utf8, b.utf8) { diff |= x ^ y }
        return diff == 0
    }

    private func challenge() throws -> HTTPResponse {
        let nonce = Self.randomToken(16)
        try locked {
            let now = Date()
            nonces = nonces.filter { now.timeIntervalSince($0.value) < 120 }
            if nonces.count > 10_000 { throw HTTPError(429, "Busy") }
            nonces[nonce] = now
        }
        return .json(200, ["nonce": nonce])
    }

    private func checkLockout(_ ip: String) throws {
        if let until = locked({ lockedUntil[ip] }), until > Date() {
            throw HTTPError(429, "Too many wrong PINs. Try again in \(Int(until.timeIntervalSinceNow) + 1) s.")
        }
    }

    private func fail(_ ip: String) {
        locked {
            let n = (failures[ip] ?? 0) + 1
            failures[ip] = n
            if n >= 5 { lockedUntil[ip] = Date().addingTimeInterval(min(3600, 30 * pow(2, Double(n - 5)))) }
        }
    }

    private static func json(_ body: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }

    private func auth(_ req: HTTPRequest, body: Data) throws -> HTTPResponse {
        let ip = req.remoteHost
        try checkLockout(ip)
        let j = Self.json(body)
        let nonce = j["nonce"] as? String ?? ""
        let proof = j["proof"] as? String ?? ""
        let clientName = String((j["clientName"] as? String ?? "").trimmingCharacters(in: .whitespaces).prefix(100))
        let clientId = (j["clientId"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard locked({ nonces.removeValue(forKey: nonce) }) != nil else {
            throw HTTPError(400, "Challenge expired, try again")
        }
        guard Self.sameText(proof, Self.pinProof(pin: pin, nonce: nonce, fingerprint: fingerprint)) else {
            fail(ip)
            log("Wrong PIN from \(clientName.isEmpty ? ip : clientName)")
            throw HTTPError(401, "Wrong PIN")
        }
        let name = clientName.isEmpty ? ip : clientName
        var deviceKey: String?
        if j["remember"] as? Bool == true && !clientId.isEmpty {
            var b = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
            let key = b.map { String(format: "%02x", $0) }.joined()
            deviceKey = key
            locked {
                _trusted.removeAll { $0.clientId == clientId }
                _trusted.append(TrustedDevice(clientId: clientId, clientName: name, deviceKey: key, addedAt: Date(), lastSeen: Date()))
            }
            onTrustedChange?()
        }
        let token = Self.randomToken(32)
        locked {
            failures[ip] = nil
            sessions[token] = Session(clientName: name, address: ip, clientId: clientId, viaDevice: deviceKey != nil)
        }
        log("\(name) connected")
        var out: [String: Any] = ["token": token]
        if let deviceKey { out["deviceKey"] = deviceKey }
        return .json(200, out)
    }

    private func authDevice(_ req: HTTPRequest, body: Data) throws -> HTTPResponse {
        let ip = req.remoteHost
        try checkLockout(ip)
        let j = Self.json(body)
        let nonce = j["nonce"] as? String ?? ""
        let proof = j["proof"] as? String ?? ""
        let clientId = j["clientId"] as? String ?? ""
        guard locked({ nonces.removeValue(forKey: nonce) }) != nil else {
            throw HTTPError(400, "Challenge expired, try again")
        }
        guard let t = locked({ _trusted.first { $0.clientId == clientId } }),
              Self.sameText(proof, Self.deviceProof(deviceKey: t.deviceKey, nonce: nonce, fingerprint: fingerprint)) else {
            fail(ip)
            throw HTTPError(401, "This device is not trusted any more. Enter the PIN.")
        }
        let token = Self.randomToken(32)
        locked {
            failures[ip] = nil
            if let i = _trusted.firstIndex(where: { $0.clientId == clientId }) { _trusted[i].lastSeen = Date() }
            sessions[token] = Session(clientName: t.clientName, address: ip, clientId: clientId, viaDevice: true)
        }
        onTrustedChange?()
        log("\(t.clientName) connected")
        return .json(200, ["token": token])
    }

    private func authorize(_ req: HTTPRequest) throws -> Session {
        var token: String?
        if let a = req.headers["authorization"], a.hasPrefix("Bearer ") { token = String(a.dropFirst(7)) } else { token = req.query["t"] }
        guard let token, let s = locked({ () -> Session? in
            sessions[token]?.lastSeen = Date()
            return sessions[token]
        }) else { throw HTTPError(401, "PIN required") }
        return s
    }

    // MARK: paths

    private func root(_ req: HTTPRequest) throws -> SharedRoot {
        guard let r = roots.first(where: { $0.id == req.q("root") }) else { throw HTTPError(404, "Shared folder not found") }
        return r
    }

    private static func realPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Maps a client relative path to a URL inside the root, refusing anything that escapes it.
    func resolve(_ root: SharedRoot, _ rel: String, mustExist: Bool = true) throws -> URL {
        let parts = rel.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        for p in parts where p == "." || p == ".." || p.contains("\0") {
            throw HTTPError(400, "Invalid path")
        }
        var url = root.url
        for p in parts { url.appendPathComponent(p) }
        let rootReal = Self.realPath(root.url)
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path) {
            if mustExist { throw HTTPError(404, "Not found") }
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        let real = Self.realPath(probe)
        let prefix = rootReal.hasSuffix("/") ? rootReal : rootReal + "/"
        guard real == rootReal || real.hasPrefix(prefix) else { throw HTTPError(403, "Outside shared folder") }
        return url
    }

    private func rel(_ root: SharedRoot, _ url: URL) -> String {
        let base = root.url.standardizedFileURL.pathComponents
        let comps = url.standardizedFileURL.pathComponents
        return comps.dropFirst(base.count).joined(separator: "/")
    }

    private static let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isRegularFileKey]

    private func entry(_ root: SharedRoot, _ url: URL) -> [String: Any]? {
        let target = url.resolvingSymlinksInPath()
        guard let v = try? target.resourceValues(forKeys: Set(Self.keys)) else { return nil }
        let dir = v.isDirectory ?? false
        if !dir && !(v.isRegularFile ?? false) { return nil }
        var e: [String: Any] = [
            "name": url.lastPathComponent,
            "path": rel(root, url),
            "dir": dir,
            "size": dir ? 0 : (v.fileSize ?? 0),
        ]
        if let d = v.contentModificationDate { e["mtime"] = Int64(d.timeIntervalSince1970 * 1000) }
        return e
    }

    // MARK: operations

    private func list(_ req: HTTPRequest) throws -> HTTPResponse {
        let r = try root(req)
        let url = try resolve(r, req.q("path"))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw HTTPError(404, "Not a folder")
        }
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Self.keys, options: [])
        } catch {
            throw HTTPError(403, "Permission denied")
        }
        return .json(200, ["entries": items.compactMap { entry(r, $0) }])
    }

    private func search(_ req: HTTPRequest) throws -> HTTPResponse {
        let r = try root(req)
        let start = try resolve(r, req.q("path"))
        let term = req.q("q").trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { throw HTTPError(400, "Empty search") }
        let limit = Int(req.q("limit")) ?? 300
        let deadline = Date().addingTimeInterval(10)
        let home = FileManager.default.homeDirectoryForCurrentUser_.standardizedFileURL.path
        var results: [[String: Any]] = []
        var truncated = false
        let en = FileManager.default.enumerator(at: start, includingPropertiesForKeys: [.isDirectoryKey],
                                                options: [], errorHandler: { _, _ in true })
        while let url = en?.nextObject() as? URL {
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil, let e = entry(r, url) {
                results.append(e)
            }
            if isDir && (name.hasPrefix(".") || name == "node_modules"
                || (name == "Library" && url.deletingLastPathComponent().standardizedFileURL.path == home)) {
                en?.skipDescendants()
            }
            if results.count >= limit || Date() > deadline { truncated = true; break }
        }
        return .json(200, ["results": results, "truncated": truncated])
    }

    private static func checkWritable(_ r: SharedRoot) throws {
        if r.readOnly { throw HTTPError(403, "This folder is read-only") }
    }

    private func manifest(_ req: HTTPRequest) throws -> HTTPResponse {
        let r = try root(req)
        let start = try resolve(r, req.q("path"))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: start.path, isDirectory: &isDir), isDir.boolValue else {
            throw HTTPError(404, "Not a folder")
        }
        var entries: [[String: Any]] = []
        var truncated = false
        var queue = [start]
        while !queue.isEmpty && !truncated {
            let dir = queue.removeFirst()
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Self.keys + [.isSymbolicLinkKey]) else { continue }
            for u in items {
                let name = u.lastPathComponent
                if name.hasPrefix(".") || name == "node_modules" || name.hasSuffix(".lfpart") { continue }
                let v = try? u.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if v?.isSymbolicLink == true && v?.isDirectory != true {
                    // a symlink: include files it points to inside the root, skip linked folders
                    let real = u.resolvingSymlinksInPath()
                    if (try? real.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                }
                guard let e = entry(r, u) else { continue }
                entries.append(e)
                if e["dir"] as? Bool == true && v?.isSymbolicLink != true { queue.append(u) }
                if entries.count >= 100_000 { truncated = true; break }
            }
        }
        return .json(200, ["entries": entries, "truncated": truncated])
    }

    static func etag(size: Int64, mtime: Date?) -> String {
        "\"\(size)-\(Int64((mtime?.timeIntervalSince1970 ?? 0) * 1000))\""
    }

    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    private func download(_ req: HTTPRequest, _ s: Session) throws -> HTTPResponse {
        let r = try root(req)
        let url = try resolve(r, req.q("path"))
        let real = url.resolvingSymlinksInPath()
        guard let v = try? real.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]), v.isRegularFile == true else {
            throw HTTPError(404, "Not a file")
        }
        guard FileManager.default.isReadableFile(atPath: real.path) else { throw HTTPError(403, "Permission denied") }
        let size = Int64(v.fileSize ?? 0)
        let tag = Self.etag(size: size, mtime: v.contentModificationDate)
        let name = url.lastPathComponent
        var headers = [
            "Content-Disposition": "attachment; filename*=UTF-8''\(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file")",
            "Accept-Ranges": "bytes",
            "ETag": tag,
        ]
        if let m = v.contentModificationDate { headers["Last-Modified"] = Self.httpDate.string(from: m) }
        var start: Int64 = 0, end = size - 1, status = 200
        if let range = req.headers["range"], req.headers["if-range"].map({ $0 == tag }) ?? true,
           range.hasPrefix("bytes="), !range.contains(",") {
            let spec = range.dropFirst(6).trimmingCharacters(in: .whitespaces)
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 {
                var a: Int64?, b: Int64?
                if parts[0].isEmpty, let n = Int64(parts[1]), n > 0 { a = max(0, size - n); b = size - 1 }
                else if let x = Int64(parts[0]) { a = x; b = parts[1].isEmpty ? size - 1 : Int64(parts[1]).map { min($0, size - 1) } }
                if let a, let b {
                    if a >= size || b < a {
                        return .json(416, ["error": "Range not satisfiable", "size": size], ["Content-Range": "bytes */\(size)"])
                    }
                    start = a; end = b; status = 206
                    headers["Content-Range"] = "bytes \(a)-\(b)/\(size)"
                }
            }
        }
        if status == 200 && req.method == "GET" { log("\(s.clientName) is downloading \(name)") }
        var reply = FileReply(url: real, offset: start, length: max(0, end - start + 1), status: status,
                              type: MimeTypes.of(name), headers: headers, headOnly: req.method == "HEAD")
        if req.method == "GET" && size > 0 {
            reply.track = FileReply.Track(key: "\(s.clientId.isEmpty ? s.clientName : s.clientId)|\(r.id)|\(rel(r, url))",
                                          name: name, clientName: s.clientName, size: size)
        }
        return .file(reply)
    }

    private func thumb(_ req: HTTPRequest) throws -> HTTPResponse {
        let r = try root(req)
        let url = try resolve(r, req.q("path")).resolvingSymlinksInPath()
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw HTTPError(404, "Not a file") }
        let size = min(1024, max(16, Int(req.q("size")) ?? 256))
        guard let jpeg = Self.thumbnail(url, size: size) else { throw HTTPError(415, "No preview for this file") }
        return .data(200, "image/jpeg", jpeg)
    }

    /// A JPEG at most size×size from Quick Look (photos, videos, PDFs and more), or nil.
    static func thumbnail(_ url: URL, size: Int) -> Data? {
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: 1,
                                               representationTypes: .thumbnail)
        let sem = DispatchSemaphore(value: 0)
        var image: CGImage?
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            image = rep?.cgImage
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 15) == .success, let image else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private static func checkName(_ n: String) throws {
        if n.isEmpty || n == "." || n == ".." || n.contains("/") || n.contains("\\") || n.contains("\0") || n.contains(":") {
            throw HTTPError(400, "Invalid name")
        }
    }

    private func mkdir(_ req: HTTPRequest) throws -> HTTPResponse {
        let r = try root(req)
        try Self.checkWritable(r)
        let name = req.q("name").trimmingCharacters(in: .whitespaces)
        try Self.checkName(name)
        let dir = try resolve(r, req.q("path"))
        let target = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: target.path) { throw HTTPError(409, "Already exists") }
        do { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) } catch {
            throw HTTPError(403, "Permission denied")
        }
        return .json(200, ["path": rel(r, target)])
    }

    private func delete(_ req: HTTPRequest, _ s: Session) throws -> HTTPResponse {
        let r = try root(req)
        try Self.checkWritable(r)
        let relPath = req.q("path").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !relPath.isEmpty else { throw HTTPError(400, "Can't delete the shared folder itself") }
        let url = try resolve(r, relPath)
        guard url.standardizedFileURL.path != r.url.standardizedFileURL.path else { throw HTTPError(400, "Can't delete the shared folder itself") }
        do {
            #if os(macOS)
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            #else
            try FileManager.default.removeItem(at: url)
            #endif
        } catch {
            do { try FileManager.default.removeItem(at: url) } catch { throw HTTPError(403, "Permission denied") }
        }
        log("\(s.clientName) deleted \(url.lastPathComponent)")
        return .json(200, ["ok": true])
    }

    private func clipboardGet() throws -> HTTPResponse {
        guard clipboardEnabled else { throw HTTPError(403, "Clipboard sharing is off on this device") }
        guard let text = clipboardRead?() else {
            throw HTTPError(409, LFProtocol.platform == "ios" ? "Open LocalFiles on the \(deviceKind) to use its clipboard" : "The clipboard can't be read right now")
        }
        return .json(200, ["text": text, "updatedAt": Int64(Date().timeIntervalSince1970 * 1000)])
    }

    private func clipboardSet(_ body: Data, _ s: Session) throws -> HTTPResponse {
        guard clipboardEnabled else { throw HTTPError(403, "Clipboard sharing is off on this device") }
        let text = Self.json(body)["text"] as? String ?? ""
        guard text.utf8.count <= 1 << 20 else { throw HTTPError(413, "Too large") }
        guard clipboardWrite?(text) == true else {
            throw HTTPError(409, LFProtocol.platform == "ios" ? "Open LocalFiles on the \(deviceKind) to use its clipboard" : "The clipboard can't be changed right now")
        }
        return .json(200, ["ok": true])
    }

    // MARK: uploads

    struct UploadTarget {
        let root: SharedRoot
        let dir: URL
        let name: String
        let part: URL
        let expected: Int64
        let clientName: String
    }

    /// Validates a single-request upload before its body is read.
    func beginUpload(_ req: HTTPRequest) throws -> UploadTarget {
        let s = try authorize(req)
        let r = try root(req)
        try Self.checkWritable(r)
        let name = req.q("name").trimmingCharacters(in: .whitespaces)
        try Self.checkName(name)
        let dir = try resolve(r, req.q("path"))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw HTTPError(404, "Folder not found")
        }
        guard FileManager.default.isWritableFile(atPath: dir.path) else { throw HTTPError(403, "Permission denied") }
        try? FileManager.default.createDirectory(at: uploadTempDir, withIntermediateDirectories: true)
        let part = uploadTempDir.appendingPathComponent(Self.randomToken(12) + ".lfpart")
        return UploadTarget(root: r, dir: dir, name: name, part: part, expected: req.contentLength, clientName: s.clientName)
    }

    func finishUpload(_ t: UploadTarget) -> HTTPResponse {
        let size = (try? FileManager.default.attributesOfItem(atPath: t.part.path)[.size] as? Int64) ?? -1
        guard size == t.expected else {
            try? FileManager.default.removeItem(at: t.part)
            return .json(400, ["error": "Upload incomplete"])
        }
        do {
            let final = try Self.moveIntoPlace(t.part, dir: t.dir, name: t.name, overwrite: false)
            log("\(t.clientName) sent you \(final.lastPathComponent)")
            onReceived?(t.clientName, final)
            return .json(200, ["name": final.lastPathComponent, "path": rel(t.root, final)])
        } catch {
            try? FileManager.default.removeItem(at: t.part)
            return .json(500, ["error": "Could not save the file"])
        }
    }

    private static let moveLock = NSLock()

    static func moveIntoPlace(_ temp: URL, dir: URL, name: String, overwrite: Bool) throws -> URL {
        moveLock.lock(); defer { moveLock.unlock() }
        let target = overwrite ? dir.appendingPathComponent(name) : freeName(dir, name)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir) {
            if isDir.boolValue { throw HTTPError(409, "A folder with that name exists") }
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: target)
        }
        return target
    }

    private func uploadStart(_ body: Data, _ s: Session) throws -> HTTPResponse {
        let j = Self.json(body)
        locked {
            for (k, u) in uploads where Date().timeIntervalSince(u.touched) > 86400 {
                uploads[k] = nil
                try? FileManager.default.removeItem(at: u.temp)
            }
        }
        guard let r = roots.first(where: { $0.id == (j["root"] as? String ?? "") }) else { throw HTTPError(404, "Shared folder not found") }
        try Self.checkWritable(r)
        let name = (j["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        try Self.checkName(name)
        guard let size = (j["size"] as? NSNumber)?.int64Value, size >= 0 else { throw HTTPError(400, "size is required") }
        let dir = try resolve(r, j["path"] as? String ?? "")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw HTTPError(404, "Folder not found")
        }
        try? FileManager.default.createDirectory(at: uploadTempDir, withIntermediateDirectories: true)
        let id = Self.randomToken(18)
        let u = UploadSession(id: id, rootId: r.id, dir: dir, name: name, temp: uploadTempDir.appendingPathComponent(id + ".lfpart"),
                              size: size, mtime: (j["mtime"] as? NSNumber)?.int64Value, overwrite: j["overwrite"] as? Bool == true)
        u.clientName = s.clientName
        FileManager.default.createFile(atPath: u.temp.path, contents: nil)
        if size == 0 {
            let final = try finish(u)
            return .json(200, ["id": id, "offset": 0, "done": true, "name": final.lastPathComponent, "path": rel(r, final)])
        }
        locked { uploads[id] = u }
        return .json(200, ["id": id, "offset": 0])
    }

    private func finish(_ u: UploadSession) throws -> URL {
        locked { uploads[u.id] = nil }
        let final = try Self.moveIntoPlace(u.temp, dir: u.dir, name: u.name, overwrite: u.overwrite)
        if let ms = u.mtime {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(ms) / 1000)], ofItemAtPath: final.path)
        }
        return final
    }

    struct ChunkTarget {
        let upload: UploadSession
        let handle: FileHandle
        let clientName: String
    }

    /// Validates a chunk before its body is read, and opens the temp file at the right offset.
    func beginChunk(_ req: HTTPRequest) throws -> ChunkTarget {
        let s = try authorize(req)
        guard let u = locked({ uploads[req.q("id")] }) else { throw HTTPError(404, "Upload not found") }
        guard let offset = Int64(req.q("offset")) else { throw HTTPError(400, "offset is required") }
        guard req.contentLength <= Self.maxChunk else { throw HTTPError(413, "Chunk too large") }
        try locked {
            if u.busy { throw HTTPError(409, "Wrong offset", body: ["error": "Another chunk is being written", "offset": u.offset]) }
            if offset != u.offset { throw HTTPError(409, "Wrong offset", body: ["error": "Wrong offset", "offset": u.offset]) }
            if u.offset + req.contentLength > u.size { throw HTTPError(400, "More bytes than the file size") }
            u.busy = true
            u.touched = Date()
        }
        do {
            let fh = try FileHandle(forWritingTo: u.temp)
            try fh.truncate(atOffset: UInt64(u.offset))
            try fh.seek(toOffset: UInt64(u.offset))
            return ChunkTarget(upload: u, handle: fh, clientName: s.clientName)
        } catch {
            locked { u.busy = false }
            throw HTTPError(500, "Could not write the file")
        }
    }

    func finishChunk(_ t: ChunkTarget) -> HTTPResponse {
        try? t.handle.close()
        let u = t.upload
        let size = (try? FileManager.default.attributesOfItem(atPath: u.temp.path)[.size] as? Int64) ?? u.offset
        locked { u.offset = size; u.busy = false }
        guard size == u.size else { return .json(200, ["offset": size, "done": false]) }
        do {
            let final = try finish(u)
            log("\(t.clientName) sent you \(final.lastPathComponent)")
            onReceived?(t.clientName, final)
            let r = roots.first { $0.id == u.rootId }
            return .json(200, ["offset": size, "done": true, "name": final.lastPathComponent, "path": r.map { rel($0, final) } ?? final.lastPathComponent])
        } catch let e as HTTPError {
            return .json(e.status, ["error": e.message])
        } catch {
            return .json(500, ["error": "Could not save the file"])
        }
    }

    /// "a.txt", then "a (1).txt", "a (2).txt", ... whichever doesn't exist yet.
    static func freeName(_ dir: URL, _ name: String) -> URL {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var candidate = dir.appendingPathComponent(name)
        var i = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)")
            i += 1
        }
        return candidate
    }
}

extension FileManager {
    /// Home folder on macOS; the app container on iOS.
    var homeDirectoryForCurrentUser_: URL {
        #if os(macOS)
        return homeDirectoryForCurrentUser
        #else
        return URL(fileURLWithPath: NSHomeDirectory())
        #endif
    }
}
