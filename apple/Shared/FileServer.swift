import CryptoKit
import Foundation
import Network

struct SharedRoot: Hashable {
    let id: String
    let name: String
    let url: URL
}

/// Serves this device's shared folders to other LocalFiles devices.
final class FileServer {
    private struct Session { let clientName: String; let address: String }

    let deviceId: String
    private let lock = NSLock()
    private var _deviceName: String
    private var _pin: String
    private var _roots: [SharedRoot]
    private var _allowUploads: Bool
    private var nonces: [String: Date] = [:]
    private var sessions: [String: Session] = [:]
    private var failures: [String: Int] = [:]
    private var lockedUntil: [String: Date] = [:]
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private let queue = DispatchQueue(label: "localfiles.server")

    /// Called (on a background queue) with things the host may want to show.
    var onActivity: ((String) -> Void)?
    /// Called (on a background queue) when the listener's state changes.
    var onStateChange: ((Bool, String?) -> Void)?
    private(set) var port: UInt16 = 0

    init(deviceId: String, deviceName: String, pin: String, roots: [SharedRoot], allowUploads: Bool) {
        self.deviceId = deviceId
        _deviceName = deviceName
        _pin = pin
        _roots = roots
        _allowUploads = allowUploads
    }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var deviceName: String {
        get { locked { _deviceName } }
        set {
            locked { _deviceName = newValue }
            listener?.service = makeService()
        }
    }
    var pin: String {
        get { locked { _pin } }
        set { locked { if newValue != _pin { _pin = newValue; sessions.removeAll() } } }
    }
    var roots: [SharedRoot] {
        get { locked { _roots } }
        set { locked { _roots = newValue } }
    }
    var allowUploads: Bool {
        get { locked { _allowUploads } }
        set { locked { _allowUploads = newValue } }
    }
    var connectedClients: [String] {
        locked { Array(Set(sessions.values.map { "\($0.clientName) (\($0.address))" })).sorted() }
    }

    private func makeService() -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["id"] = deviceId
        let name = deviceName.replacingOccurrences(of: ".", with: " ")
        return NWListener.Service(name: name, type: LFProtocol.serviceType, domain: nil, txtRecord: txt)
    }

    // MARK: lifecycle

    /// Starts listening (and announcing over Bonjour). Falls back to any free port if the default is taken.
    func start(port: UInt16 = LFProtocol.defaultPort) {
        stop()
        let params = NWParameters.tcp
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

    // MARK: routing

    func route(_ req: HTTPRequest, body: Data) throws -> HTTPResponse {
        switch (req.method, req.path) {
        case ("GET", "/api/info"):
            return .json(200, ["app": LFProtocol.appId, "protocol": LFProtocol.version, "id": deviceId,
                               "name": deviceName, "platform": LFProtocol.platform])
        case ("GET", "/api/challenge"):
            return challenge()
        case ("POST", "/api/auth"):
            return try auth(req, body: body)
        default: break
        }
        let session = try authorize(req)
        switch (req.method, req.path) {
        case ("GET", "/api/roots"):
            return .json(200, ["roots": roots.map { ["id": $0.id, "name": $0.name] }, "allowUploads": allowUploads])
        case ("GET", "/api/list"):
            return try list(req)
        case ("GET", "/api/search"):
            return try search(req)
        case ("GET", "/api/file"):
            return try download(req, session)
        case ("POST", "/api/mkdir"):
            return try mkdir(req)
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

    static func pinProof(pin: String, nonce: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: SymmetricKey(data: Data(pin.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private func challenge() -> HTTPResponse {
        let nonce = Self.randomToken(16)
        locked {
            let now = Date()
            nonces = nonces.filter { now.timeIntervalSince($0.value) < 120 }
            nonces[nonce] = now
        }
        return .json(200, ["nonce": nonce])
    }

    private func auth(_ req: HTTPRequest, body: Data) throws -> HTTPResponse {
        let ip = req.remoteHost
        if let until = locked({ lockedUntil[ip] }), until > Date() {
            throw HTTPError(429, "Too many wrong PINs. Try again in \(Int(until.timeIntervalSinceNow) + 1) s.")
        }
        let j = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let nonce = j["nonce"] as? String ?? ""
        let proof = j["proof"] as? String ?? ""
        let clientName = (j["clientName"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard locked({ nonces.removeValue(forKey: nonce) }) != nil else {
            throw HTTPError(400, "Challenge expired, try again")
        }
        let expected = Self.pinProof(pin: pin, nonce: nonce)
        // Constant-time compare.
        var diff = UInt8(proof.utf8.count == expected.utf8.count ? 0 : 1)
        for (a, b) in zip(proof.utf8, expected.utf8) { diff |= a ^ b }
        if diff != 0 {
            locked {
                let n = (failures[ip] ?? 0) + 1
                failures[ip] = n
                if n >= 5 { lockedUntil[ip] = Date().addingTimeInterval(Double(30 * (n - 4))) }
            }
            log("Wrong PIN from \(clientName.isEmpty ? ip : clientName)")
            throw HTTPError(401, "Wrong PIN")
        }
        let token = Self.randomToken(32)
        let s = Session(clientName: clientName.isEmpty ? ip : clientName, address: ip)
        locked {
            failures[ip] = nil
            sessions[token] = s
        }
        log("\(s.clientName) connected")
        return .json(200, ["token": token])
    }

    private func authorize(_ req: HTTPRequest) throws -> Session {
        var token: String?
        if let a = req.headers["authorization"], a.hasPrefix("Bearer ") { token = String(a.dropFirst(7)) } else { token = req.query["t"] }
        guard let token, let s = locked({ sessions[token] }) else { throw HTTPError(401, "PIN required") }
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

    private func download(_ req: HTTPRequest, _ s: Session) throws -> HTTPResponse {
        let r = try root(req)
        let url = try resolve(r, req.q("path"))
        let real = url.resolvingSymlinksInPath()
        guard let v = try? real.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true else {
            throw HTTPError(404, "Not a file")
        }
        guard FileManager.default.isReadableFile(atPath: real.path) else { throw HTTPError(403, "Permission denied") }
        log("\(s.clientName) is downloading \(url.lastPathComponent)")
        return .file(real, Int64(v.fileSize ?? 0), url.lastPathComponent)
    }

    private static func checkName(_ n: String) throws {
        if n.isEmpty || n == "." || n == ".." || n.contains("/") || n.contains("\\") || n.contains("\0") || n.contains(":") {
            throw HTTPError(400, "Invalid name")
        }
    }

    private func mkdir(_ req: HTTPRequest) throws -> HTTPResponse {
        guard allowUploads else { throw HTTPError(403, "This device does not accept uploads") }
        let r = try root(req)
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

    struct UploadTarget {
        let root: SharedRoot
        let final: URL
        let part: URL
        let expected: Int64
        let clientName: String
    }

    /// Validates an upload before its body is read.
    func beginUpload(_ req: HTTPRequest) throws -> UploadTarget {
        let s = try authorize(req)
        guard allowUploads else { throw HTTPError(403, "This device does not accept uploads") }
        let r = try root(req)
        let name = req.q("name").trimmingCharacters(in: .whitespaces)
        try Self.checkName(name)
        let dir = try resolve(r, req.q("path"))
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw HTTPError(404, "Folder not found")
        }
        guard FileManager.default.isWritableFile(atPath: dir.path) else { throw HTTPError(403, "Permission denied") }
        let final = Self.freeName(dir, name)
        let part = dir.appendingPathComponent(".\(final.lastPathComponent).localfiles-part")
        return UploadTarget(root: r, final: final, part: part, expected: req.contentLength, clientName: s.clientName)
    }

    func finishUpload(_ t: UploadTarget) -> HTTPResponse {
        let size = (try? FileManager.default.attributesOfItem(atPath: t.part.path)[.size] as? Int64) ?? -1
        guard size == t.expected else {
            try? FileManager.default.removeItem(at: t.part)
            return .json(400, ["error": "Upload incomplete"])
        }
        // Pick the name again in case another upload took it meanwhile.
        let final = Self.freeName(t.final.deletingLastPathComponent(), t.final.lastPathComponent)
        do { try FileManager.default.moveItem(at: t.part, to: final) } catch {
            try? FileManager.default.removeItem(at: t.part)
            return .json(500, ["error": "Could not save the file"])
        }
        log("\(t.clientName) sent you \(final.lastPathComponent)")
        return .json(200, ["name": final.lastPathComponent, "path": rel(t.root, final)])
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
