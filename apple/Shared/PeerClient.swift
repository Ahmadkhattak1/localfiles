import Foundation
import Security

struct PeerError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

/// Lets the UI cancel a running transfer.
final class CancelToken {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private(set) var cancelled = false

    func attach(_ t: URLSessionTask) {
        lock.lock(); defer { lock.unlock() }
        task = t
        if cancelled { t.cancel() }
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        task?.cancel()
    }
}

/// Accepts the server's self-signed certificate only if its fingerprint matches the pinned one
/// (or, the first time, pins whatever it sees). See docs/PROTOCOL.md section 3.
final class PinningDelegate: NSObject, URLSessionDelegate {
    private let lock = NSLock()
    private var pinned: String?
    private(set) var identityChanged = false

    init(pinned: String?) { self.pinned = (pinned?.isEmpty ?? true) ? nil : pinned }

    var fingerprint: String? { lock.lock(); defer { lock.unlock() }; return pinned }

    static func leaf(_ trust: SecTrust) -> SecCertificate? {
        if #available(macOS 12.0, iOS 15.0, *) {
            return (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
        }
        return SecTrustGetCertificateAtIndex(trust, 0)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, let cert = Self.leaf(trust) else {
            return completionHandler(.performDefaultHandling, nil)
        }
        let fp = Identity.fingerprint(cert)
        lock.lock()
        let ok: Bool
        if pinned == nil { pinned = fp; ok = true } else if pinned == fp { ok = true } else { identityChanged = true; ok = false }
        lock.unlock()
        if ok { completionHandler(.useCredential, URLCredential(trust: trust)) } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
}

/// Talks to another device's LocalFiles server over TLS.
final class PeerClient {
    let peer: PeerInfo
    let clientName: String
    let clientId: String
    private(set) var token: String?
    private let session: URLSession
    private let pins: PinningDelegate

    /// pinnedFingerprint: the fingerprint saved for a trusted device. Any other certificate is refused.
    init(peer: PeerInfo, clientName: String, clientId: String = "", pinnedFingerprint: String? = nil) {
        self.peer = peer
        self.clientName = clientName
        self.clientId = clientId
        pins = PinningDelegate(pinned: pinnedFingerprint)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: cfg, delegate: pins, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// The server's certificate fingerprint, fixed after the first connection.
    var fingerprint: String? { pins.fingerprint }
    var identityChanged: Bool { pins.identityChanged }

    private func url(_ path: String, _ q: [String: String] = [:]) -> URL {
        var c = URLComponents(url: peer.baseURL, resolvingAgainstBaseURL: false)!
        c.path = path
        if !q.isEmpty {
            c.queryItems = q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // URLComponents leaves '+' alone; encode it so servers don't read it as a space.
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return c.url!
    }

    /// GETs /api/info at an address. Returns nil if no LocalFiles v2 device answers.
    static func probe(host: String, port: Int, timeout: TimeInterval = 3, manual: Bool = false) async -> PeerInfo? {
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        c.port = port
        c.path = "/api/info"
        guard let u = c.url else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.connectionProxyDictionary = [:]
        let pins = PinningDelegate(pinned: nil)
        let s = URLSession(configuration: cfg, delegate: pins, delegateQueue: nil)
        defer { s.finishTasksAndInvalidate() }
        guard let (data, res) = try? await s.data(from: u),
              (res as? HTTPURLResponse)?.statusCode == 200,
              let info = try? JSONDecoder().decode(InfoResponse.self, from: data),
              info.app == LFProtocol.appId, info.protocol >= 2, let fp = pins.fingerprint else { return nil }
        return PeerInfo(id: info.id, name: info.name, platform: info.platform, host: host, port: port, manual: manual,
                        fingerprint: fp, features: info.features ?? [])
    }

    private static func errorText(_ data: Data, _ status: Int) -> String {
        if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = j["error"] as? String { return e }
        return "Error \(status)"
    }

    private func wrap(_ error: Error) -> Error {
        if error is PeerError || error is CancellationError { return error }
        if (error as? URLError)?.code == .cancelled && !identityChanged { return error }
        if identityChanged {
            return PeerError(status: 495, message: "\(peer.name)'s identity changed. If LocalFiles was reinstalled there, forget this device and sign in again with the PIN.")
        }
        return PeerError(status: 0, message: "Can't reach \(peer.name): \(error.localizedDescription)")
    }

    private func call(_ method: String, _ path: String, _ q: [String: String] = [:], body: [String: Any]? = nil,
                      auth: Bool = true) async throws -> [String: Any] {
        var req = URLRequest(url: url(path, q))
        req.httpMethod = method
        if auth, let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, res: URLResponse
        do { (data, res) = try await session.data(for: req) } catch { throw wrap(error) }
        let status = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw PeerError(status: status, message: Self.errorText(data, status)) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func decode<T: Decodable>(_ any: Any?, _ type: T.Type) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: any ?? [])
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func nonce() async throws -> String {
        let ch = try await call("GET", "/api/challenge", auth: false)
        return ch["nonce"] as? String ?? ""
    }

    /// Signs in with the PIN. With remember, returns the device key to save for PIN-free sign-in.
    @discardableResult
    func login(pin: String, remember: Bool = false) async throws -> String? {
        let n = try await nonce()
        guard let fp = fingerprint else { throw PeerError(status: 0, message: "No certificate seen") }
        let r = try await call("POST", "/api/auth", body: [
            "nonce": n, "proof": FileServer.pinProof(pin: pin, nonce: n, fingerprint: fp),
            "clientId": clientId, "clientName": clientName, "remember": remember,
        ], auth: false)
        token = r["token"] as? String
        return r["deviceKey"] as? String
    }

    /// Signs in as a trusted device. Throws 401 if the server no longer trusts us.
    func login(deviceKey: String) async throws {
        let n = try await nonce()
        guard let fp = fingerprint else { throw PeerError(status: 0, message: "No certificate seen") }
        let r = try await call("POST", "/api/auth/device", body: [
            "nonce": n, "clientId": clientId, "proof": FileServer.deviceProof(deviceKey: deviceKey, nonce: n, fingerprint: fp),
        ], auth: false)
        token = r["token"] as? String
    }

    func roots() async throws -> (roots: [RemoteRoot], clipboard: Bool) {
        let j = try await call("GET", "/api/roots")
        return (try decode(j["roots"], [RemoteRoot].self), j["clipboard"] as? Bool ?? false)
    }

    func list(root: String, path: String) async throws -> [RemoteEntry] {
        let j = try await call("GET", "/api/list", ["root": root, "path": path])
        return try decode(j["entries"], [RemoteEntry].self)
    }

    func search(root: String, path: String, query: String) async throws -> (results: [RemoteEntry], truncated: Bool) {
        let j = try await call("GET", "/api/search", ["root": root, "path": path, "q": query])
        return (try decode(j["results"], [RemoteEntry].self), j["truncated"] as? Bool ?? false)
    }

    func manifest(root: String, path: String) async throws -> (entries: [RemoteEntry], truncated: Bool) {
        let j = try await call("GET", "/api/manifest", ["root": root, "path": path])
        return (try decode(j["entries"], [RemoteEntry].self), j["truncated"] as? Bool ?? false)
    }

    @discardableResult
    func mkdir(root: String, path: String, name: String) async throws -> String {
        let j = try await call("POST", "/api/mkdir", ["root": root, "path": path, "name": name])
        return j["path"] as? String ?? ""
    }

    func delete(root: String, path: String) async throws {
        _ = try await call("POST", "/api/delete", ["root": root, "path": path])
    }

    func clipboard() async throws -> String {
        try await call("GET", "/api/clipboard")["text"] as? String ?? ""
    }

    func setClipboard(_ text: String) async throws {
        _ = try await call("POST", "/api/clipboard", body: ["text": text])
    }

    /// A JPEG thumbnail, or nil if the server can't make one.
    func thumb(root: String, path: String, size: Int = 256) async -> Data? {
        var req = URLRequest(url: url("/api/thumb", ["root": root, "path": path, "size": String(size)]))
        req.setValue("Bearer \(token ?? "")", forHTTPHeaderField: "Authorization")
        guard let (data, res) = try? await session.data(for: req), (res as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    private static func transient(_ e: Error) -> Bool {
        if let p = e as? PeerError { return p.status == 0 }
        if let u = e as? URLError { return u.code != .cancelled }
        return false
    }

    /// Downloads a remote file to `dest`, replacing it if present. Survives dropped connections by
    /// resuming where it stopped (the server supports Range and ETag).
    func download(root: String, path: String, to dest: URL, cancel: CancelToken? = nil,
                  progress: @escaping (Int64, Int64) -> Void) async throws {
        var resumeData: Data?
        var attempt = 0
        while true {
            do {
                try await downloadOnce(root: root, path: path, to: dest, resumeData: resumeData, cancel: cancel, progress: progress)
                return
            } catch let e as ResumableError {
                attempt += 1
                if cancel?.cancelled == true || identityChanged || attempt > 8 { throw wrap(e.underlying) }
                resumeData = e.resumeData
                try await Task.sleep(nanoseconds: UInt64(min(30, 1 << attempt)) * 1_000_000_000)
            }
        }
    }

    private struct ResumableError: Error { let underlying: Error; let resumeData: Data? }

    private func downloadOnce(root: String, path: String, to dest: URL, resumeData: Data?, cancel: CancelToken?,
                              progress: @escaping (Int64, Int64) -> Void) async throws {
        var req = URLRequest(url: url("/api/file", ["root": root, "path": path]))
        req.setValue("Bearer \(token ?? "")", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 120
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var observation: NSKeyValueObservation?
            let handler: (URL?, URLResponse?, Error?) -> Void = { tmp, res, err in
                observation?.invalidate()
                if let err {
                    let data = (err as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                    if Self.transient(err) && cancel?.cancelled != true {
                        return cont.resume(throwing: ResumableError(underlying: err, resumeData: data))
                    }
                    return cont.resume(throwing: self.wrap(err))
                }
                let status = (res as? HTTPURLResponse)?.statusCode ?? 0
                guard let tmp else { return cont.resume(throwing: PeerError(status: status, message: "Download failed")) }
                guard status == 200 || status == 206 else {
                    let data = (try? Data(contentsOf: tmp)) ?? Data()
                    return cont.resume(throwing: PeerError(status: status, message: Self.errorText(data, status)))
                }
                let got = ((try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size]) as? Int64) ?? -1
                let expected: Int64
                if status == 206, let cr = (res as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"),
                   let total = cr.split(separator: "/").last.flatMap({ Int64($0) }) {
                    expected = total
                } else {
                    expected = res?.expectedContentLength ?? -1
                }
                if expected >= 0 && got != expected {
                    return cont.resume(throwing: ResumableError(underlying: PeerError(status: 0, message: "Connection lost during download"), resumeData: nil))
                }
                do {
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    if let lm = (res as? HTTPURLResponse)?.value(forHTTPHeaderField: "Last-Modified"), let d = Self.httpDate.date(from: lm) {
                        try? FileManager.default.setAttributes([.modificationDate: d], ofItemAtPath: dest.path)
                    }
                    progress(got, got)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
            let task = resumeData.map { session.downloadTask(withResumeData: $0, completionHandler: handler) }
                ?? session.downloadTask(with: req, completionHandler: handler)
            observation = task.observe(\.countOfBytesReceived) { t, _ in
                progress(t.countOfBytesReceived, t.countOfBytesExpectedToReceive)
            }
            cancel?.attach(task)
            task.resume()
        }
    }

    static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    /// Uploads a local file into a remote folder. Returns the name it was saved as.
    /// Large files (or overwrites) go in resumable 8 MB chunks that survive dropped connections.
    @discardableResult
    func upload(root: String, dir: String, file: URL, name: String? = nil, overwrite: Bool = false, cancel: CancelToken? = nil,
                progress: @escaping (Int64, Int64) -> Void) async throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attrs[.size] as? Int64) ?? 0
        let mtime = Int64(((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970 * 1000)
        let name = name ?? file.lastPathComponent
        if size <= FileServer.smallUploadLimit && !overwrite {
            var attempt = 0
            while true {
                do { return try await uploadSmall(root: root, dir: dir, file: file, name: name, size: size, cancel: cancel, progress: progress) } catch {
                    attempt += 1
                    if !Self.transient(error) || cancel?.cancelled == true || identityChanged || attempt > 4 { throw wrap(error) }
                    try await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
                }
            }
        }
        let start = try await call("POST", "/api/upload/start", body: [
            "root": root, "path": dir, "name": name, "size": size, "mtime": mtime, "overwrite": overwrite,
        ])
        if start["done"] as? Bool == true { return start["name"] as? String ?? name }
        guard let id = start["id"] as? String else { throw PeerError(status: 0, message: "The other device didn't start the upload") }
        let fh = try FileHandle(forReadingFrom: file)
        defer { try? fh.close() }
        var offset: Int64 = 0
        var failures = 0
        let chunk = 8 << 20
        while true {
            if cancel?.cancelled == true { throw CancellationError() }
            do {
                try fh.seek(toOffset: UInt64(offset))
                let data = try fh.read(upToCount: chunk) ?? Data()
                if data.isEmpty && offset < size { throw PeerError(status: -1, message: "The file got shorter while sending") }
                let j = try await sendChunk(id: id, offset: offset, data: data, total: size, cancel: cancel, progress: progress)
                if let o = j["offset"] as? NSNumber { offset = o.int64Value }
                failures = 0
                progress(offset, size)
                if j["done"] as? Bool == true { return j["name"] as? String ?? name }
            } catch {
                failures += 1
                if !Self.transient(error) || cancel?.cancelled == true || identityChanged || failures >= 10 { throw wrap(error) }
                try await Task.sleep(nanoseconds: UInt64(min(30, 1 << failures)) * 1_000_000_000)
                do {
                    let st = try await call("GET", "/api/upload/status", ["id": id])
                    if let o = st["offset"] as? NSNumber { offset = o.int64Value }
                } catch let e as PeerError where e.status == 404 {
                    throw PeerError(status: 0, message: "The upload expired on the other device")
                } catch { /* still offline: try again */ }
            }
        }
    }

    private func sendChunk(id: String, offset: Int64, data: Data, total: Int64, cancel: CancelToken?,
                           progress: @escaping (Int64, Int64) -> Void) async throws -> [String: Any] {
        var req = URLRequest(url: url("/api/upload/chunk", ["id": id, "offset": String(offset)]))
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token ?? "")", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
            var observation: NSKeyValueObservation?
            let task = session.uploadTask(with: req, from: data) { body, res, err in
                observation?.invalidate()
                if let err { return cont.resume(throwing: err) }
                let status = (res as? HTTPURLResponse)?.statusCode ?? 0
                let body = body ?? Data()
                let j = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                if status == 409, j["offset"] != nil { return cont.resume(returning: ["offset": j["offset"]!, "done": false]) }
                guard status == 200 else { return cont.resume(throwing: PeerError(status: status, message: Self.errorText(body, status))) }
                cont.resume(returning: j)
            }
            observation = task.observe(\.countOfBytesSent) { t, _ in progress(offset + t.countOfBytesSent, total) }
            cancel?.attach(task)
            task.resume()
        }
    }

    private func uploadSmall(root: String, dir: String, file: URL, name: String, size: Int64, cancel: CancelToken?,
                             progress: @escaping (Int64, Int64) -> Void) async throws -> String {
        var req = URLRequest(url: url("/api/upload", ["root": root, "path": dir, "name": name]))
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token ?? "")", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("\(size)", forHTTPHeaderField: "Content-Length")
        req.timeoutInterval = 120
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            var observation: NSKeyValueObservation?
            let task = session.uploadTask(with: req, fromFile: file) { data, res, err in
                observation?.invalidate()
                if let err { return cont.resume(throwing: err) }
                let status = (res as? HTTPURLResponse)?.statusCode ?? 0
                let data = data ?? Data()
                guard status == 200 else {
                    return cont.resume(throwing: PeerError(status: status, message: Self.errorText(data, status)))
                }
                progress(size, size)
                let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                cont.resume(returning: j?["name"] as? String ?? name)
            }
            observation = task.observe(\.countOfBytesSent) { t, _ in progress(t.countOfBytesSent, size) }
            cancel?.attach(task)
            task.resume()
        }
    }
}
