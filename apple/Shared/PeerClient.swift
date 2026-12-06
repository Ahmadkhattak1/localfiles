import Foundation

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

/// Talks to another device's LocalFiles server.
final class PeerClient {
    let peer: PeerInfo
    let clientName: String
    private(set) var token: String?
    private let session: URLSession

    init(peer: PeerInfo, clientName: String) {
        self.peer = peer
        self.clientName = clientName
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    deinit { session.invalidateAndCancel() }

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

    /// GETs /api/info at an address. Returns nil if no LocalFiles device answers.
    static func probe(host: String, port: Int, timeout: TimeInterval = 2, manual: Bool = false) async -> PeerInfo? {
        var c = URLComponents()
        c.scheme = "http"
        c.host = host
        c.port = port
        c.path = "/api/info"
        guard let u = c.url else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.connectionProxyDictionary = [:]
        let s = URLSession(configuration: cfg)
        defer { s.finishTasksAndInvalidate() }
        guard let (data, res) = try? await s.data(from: u),
              (res as? HTTPURLResponse)?.statusCode == 200,
              let info = try? JSONDecoder().decode(InfoResponse.self, from: data),
              info.app == LFProtocol.appId else { return nil }
        return PeerInfo(id: info.id, name: info.name, platform: info.platform, host: host, port: port, manual: manual)
    }

    private static func errorText(_ data: Data, _ status: Int) -> String {
        if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = j["error"] as? String { return e }
        return "Error \(status)"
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
        let (data, res) = try await session.data(for: req)
        let status = (res as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw PeerError(status: status, message: Self.errorText(data, status)) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func decode<T: Decodable>(_ any: Any?, _ type: T.Type) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: any ?? [])
        return try JSONDecoder().decode(T.self, from: data)
    }

    func login(pin: String) async throws {
        let ch = try await call("GET", "/api/challenge", auth: false)
        let nonce = ch["nonce"] as? String ?? ""
        let r = try await call("POST", "/api/auth", body: [
            "nonce": nonce, "proof": FileServer.pinProof(pin: pin, nonce: nonce), "clientName": clientName,
        ], auth: false)
        token = r["token"] as? String
    }

    func roots() async throws -> (roots: [RemoteRoot], allowUploads: Bool) {
        let j = try await call("GET", "/api/roots")
        return (try decode(j["roots"], [RemoteRoot].self), j["allowUploads"] as? Bool ?? false)
    }

    func list(root: String, path: String) async throws -> [RemoteEntry] {
        let j = try await call("GET", "/api/list", ["root": root, "path": path])
        return try decode(j["entries"], [RemoteEntry].self)
    }

    func search(root: String, path: String, query: String) async throws -> (results: [RemoteEntry], truncated: Bool) {
        let j = try await call("GET", "/api/search", ["root": root, "path": path, "q": query])
        return (try decode(j["results"], [RemoteEntry].self), j["truncated"] as? Bool ?? false)
    }

    @discardableResult
    func mkdir(root: String, path: String, name: String) async throws -> String {
        let j = try await call("POST", "/api/mkdir", ["root": root, "path": path, "name": name])
        return j["path"] as? String ?? ""
    }

    /// Downloads a remote file to `dest`, replacing it if present.
    func download(root: String, path: String, to dest: URL, cancel: CancelToken? = nil,
                  progress: @escaping (Int64, Int64) -> Void) async throws {
        var req = URLRequest(url: url("/api/file", ["root": root, "path": path]))
        req.setValue("Bearer \(token ?? "")", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 120
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var observation: NSKeyValueObservation?
            let task = session.downloadTask(with: req) { tmp, res, err in
                observation?.invalidate()
                if let err { return cont.resume(throwing: err) }
                let status = (res as? HTTPURLResponse)?.statusCode ?? 0
                guard let tmp else { return cont.resume(throwing: PeerError(status: status, message: "Download failed")) }
                guard status == 200 else {
                    let data = (try? Data(contentsOf: tmp)) ?? Data()
                    return cont.resume(throwing: PeerError(status: status, message: Self.errorText(data, status)))
                }
                let expected = res?.expectedContentLength ?? -1
                let got = ((try? FileManager.default.attributesOfItem(atPath: tmp.path)[.size]) as? Int64) ?? -1
                if expected >= 0 && got != expected {
                    return cont.resume(throwing: PeerError(status: 0, message: "Connection lost during download"))
                }
                do {
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    progress(got, got)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
            observation = task.observe(\.countOfBytesReceived) { t, _ in
                progress(t.countOfBytesReceived, t.countOfBytesExpectedToReceive)
            }
            cancel?.attach(task)
            task.resume()
        }
    }

    /// Uploads a local file into a remote folder. Returns the name it was saved as.
    @discardableResult
    func upload(root: String, dir: String, file: URL, name: String? = nil, cancel: CancelToken? = nil,
                progress: @escaping (Int64, Int64) -> Void) async throws -> String {
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? Int64) ?? 0
        var req = URLRequest(url: url("/api/upload", ["root": root, "path": dir, "name": name ?? file.lastPathComponent]))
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
                cont.resume(returning: j?["name"] as? String ?? file.lastPathComponent)
            }
            observation = task.observe(\.countOfBytesSent) { t, _ in progress(t.countOfBytesSent, size) }
            cancel?.attach(task)
            task.resume()
        }
    }
}
