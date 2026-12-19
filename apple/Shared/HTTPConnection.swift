import Foundation
import Network

/// A parsed HTTP request head.
struct HTTPRequest {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String] // lowercased keys
    var contentLength: Int64
    var keepAlive: Bool
    var remoteHost: String

    func q(_ k: String) -> String { query[k] ?? "" }

    static func parse(_ head: Data, remote: String) -> HTTPRequest? {
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let i = line.firstIndex(of: ":") else { continue }
            headers[line[..<i].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let target = String(parts[1])
        let comps = URLComponents(string: "http://x" + target)
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let path = comps?.path ?? target
        let len = Int64(headers["content-length"] ?? "") ?? 0
        let keepAlive = headers["connection"]?.lowercased() != "close" && parts[2] != "HTTP/1.0"
        return HTTPRequest(method: parts[0].uppercased(), path: path, query: query, headers: headers,
                           contentLength: len, keepAlive: keepAlive, remoteHost: remote)
    }
}

struct HTTPError: Error {
    let status: Int
    let message: String
    /// A JSON body to send instead of {"error": message}.
    var body: [String: Any]?
    init(_ status: Int, _ message: String, body: [String: Any]? = nil) { self.status = status; self.message = message; self.body = body }
}

/// A file (or part of one) to stream back.
struct FileReply {
    var url: URL
    var offset: Int64
    var length: Int64
    var status: Int
    var type: String
    var headers: [String: String]
    var headOnly: Bool
    /// Counts the bytes sent, so the app can show who is downloading what.
    var track: Track?
    struct Track { let key: String; let name: String; let clientName: String; let size: Int64 }
}

/// What a route handler wants to send back.
enum HTTPResponse {
    case json(Int, Any, [String: String] = [:])
    case file(FileReply)
    case data(Int, String, Data)
}

/// One TCP connection speaking a small subset of HTTP/1.1 (Content-Length bodies, keep-alive).
final class HTTPConnection {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private weak var server: FileServer?
    private let remote: String
    private var closed = false
    var onClose: (() -> Void)?

    init(_ conn: NWConnection, server: FileServer) {
        self.conn = conn
        self.server = server
        self.queue = DispatchQueue(label: "localfiles.conn")
        if case let .hostPort(host, _) = conn.endpoint {
            var h = "\(host)"
            if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
            remote = h
        } else {
            remote = "?"
        }
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        conn.start(queue: queue)
        readHead()
    }

    func close() {
        guard !closed else { return }
        closed = true
        conn.cancel()
        onClose?()
    }

    // MARK: reading

    private func receiveMore(_ then: @escaping (Bool) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if error != nil || (isComplete && (data?.isEmpty ?? true)) { then(false) } else { then(true) }
        }
    }

    private func readHead() {
        if let r = buffer.range(of: Data("\r\n\r\n".utf8)) {
            let head = buffer.subdata(in: buffer.startIndex..<r.lowerBound)
            buffer = Data(buffer[r.upperBound...])
            guard let req = HTTPRequest.parse(head, remote: remote) else { return close() }
            if req.headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
                return send(.json(400, ["error": "Chunked request bodies are not supported"]), keepAlive: false)
            }
            handle(req)
            return
        }
        if buffer.count > 32 * 1024 { return close() }
        receiveMore { [weak self] ok in ok ? self?.readHead() : self?.close() }
    }

    /// Reads a whole (small) body into memory.
    private func readBody(_ length: Int64, _ done: @escaping (Data?) -> Void) {
        if Int64(buffer.count) >= length {
            let n = Int(length)
            let body = Data(buffer.prefix(n))
            buffer = Data(buffer.dropFirst(n))
            return done(body)
        }
        receiveMore { [weak self] ok in ok ? self?.readBody(length, done) : done(nil) }
    }

    /// Streams `length` body bytes into a file handle.
    private func streamBody(_ length: Int64, into fh: FileHandle, _ done: @escaping (Bool) -> Void) {
        var remaining = length
        func pump() {
            if !buffer.isEmpty && remaining > 0 {
                let n = Int(min(Int64(buffer.count), remaining))
                do { try fh.write(contentsOf: buffer.prefix(n)) } catch { return done(false) }
                buffer = Data(buffer.dropFirst(n))
                remaining -= Int64(n)
            }
            if remaining == 0 { return done(true) }
            receiveMore { ok in ok ? pump() : done(false) }
        }
        pump()
    }

    // MARK: handling

    private func handle(_ req: HTTPRequest) {
        guard let server else { return close() }
        if req.method == "PUT" && req.path == "/api/upload" {
            return handleUpload(req, server: server)
        }
        if req.method == "PUT" && req.path == "/api/upload/chunk" {
            return handleChunk(req, server: server)
        }
        guard req.contentLength <= 4 * 1_048_576 else {
            return send(.json(400, ["error": "Body too large"]), keepAlive: false)
        }
        readBody(req.contentLength) { [weak self] body in
            guard let self else { return }
            guard let body else { return self.close() }
            let res: HTTPResponse
            do { res = try server.route(req, body: body) } catch let e as HTTPError {
                res = .json(e.status, e.body ?? ["error": e.message])
            } catch {
                res = .json(500, ["error": error.localizedDescription])
            }
            self.send(res, keepAlive: req.keepAlive)
        }
    }

    private func handleUpload(_ req: HTTPRequest, server: FileServer) {
        let target: FileServer.UploadTarget
        do { target = try server.beginUpload(req) } catch let e as HTTPError {
            // We can't accept the body; answer and close so the stream doesn't desync.
            return send(.json(e.status, ["error": e.message]), keepAlive: false)
        } catch {
            return send(.json(500, ["error": error.localizedDescription]), keepAlive: false)
        }
        FileManager.default.createFile(atPath: target.part.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: target.part) else {
            return send(.json(500, ["error": "Could not write the file"]), keepAlive: false)
        }
        streamBody(req.contentLength, into: fh) { [weak self] ok in
            try? fh.close()
            guard let self else { return }
            guard ok else {
                try? FileManager.default.removeItem(at: target.part)
                return self.close()
            }
            let res = server.finishUpload(target)
            self.send(res, keepAlive: req.keepAlive)
        }
    }

    private func handleChunk(_ req: HTTPRequest, server: FileServer) {
        let target: FileServer.ChunkTarget
        do { target = try server.beginChunk(req) } catch let e as HTTPError {
            return send(.json(e.status, e.body ?? ["error": e.message]), keepAlive: false)
        } catch {
            return send(.json(500, ["error": error.localizedDescription]), keepAlive: false)
        }
        streamBody(req.contentLength, into: target.handle) { [weak self] ok in
            let res = server.finishChunk(target)
            guard let self else { return }
            guard ok else { return self.close() }
            self.send(res, keepAlive: req.keepAlive)
        }
    }

    // MARK: writing

    private static func reason(_ s: Int) -> String {
        switch s {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 413: return "Content Too Large"
        case 415: return "Unsupported Media Type"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        default: return "Internal Server Error"
        }
    }

    private func head(_ status: Int, type: String, length: Int64, extra: [String: String] = [:], keepAlive: Bool) -> Data {
        var s = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\nCache-Control: no-store\r\n"
        s += keepAlive ? "Connection: keep-alive\r\n" : "Connection: close\r\n"
        for (k, v) in extra { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        return Data(s.utf8)
    }

    private func send(_ res: HTTPResponse, keepAlive: Bool) {
        switch res {
        case let .json(status, obj, extra):
            let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
            sendData(status, "application/json; charset=utf-8", body, extra: extra, keepAlive: keepAlive)
        case let .data(status, type, body):
            sendData(status, type, body, extra: [:], keepAlive: keepAlive)
        case let .file(f):
            guard let fh = try? FileHandle(forReadingFrom: f.url) else {
                return send(.json(404, ["error": "Not found"]), keepAlive: keepAlive)
            }
            let h = head(f.status, type: f.type, length: f.length, extra: f.headers, keepAlive: keepAlive)
            if f.headOnly {
                try? fh.close()
                conn.send(content: h, completion: .contentProcessed { [weak self] err in
                    guard let self else { return }
                    if err != nil || !keepAlive { self.close() } else { self.readHead() }
                })
                return
            }
            do { try fh.seek(toOffset: UInt64(f.offset)) } catch { try? fh.close(); return close() }
            conn.send(content: h, completion: .contentProcessed { _ in })
            var left = f.length
            let track = f.track
            let srv = server
            if let t = track { srv?.serveBegan(t.key, name: t.name, clientName: t.clientName, size: t.size) }
            var ended = false
            func end() {
                guard !ended else { return }
                ended = true
                try? fh.close()
                if let t = track { srv?.serveEnded(t.key) }
            }
            func next() {
                if left == 0 {
                    end()
                    return keepAlive ? self.readHead() : self.close()
                }
                let chunk: Data
                do { chunk = try fh.read(upToCount: Int(min(256 * 1024, left))) ?? Data() } catch { end(); return self.close() }
                if chunk.isEmpty { end(); return self.close() } // file shrank: we promised more bytes
                left -= Int64(chunk.count)
                conn.send(content: chunk, completion: .contentProcessed { [weak self] err in
                    if err == nil, let t = track { srv?.serveSent(t.key, chunk.count) }
                    guard let self else { end(); return }
                    if err != nil { end(); return self.close() }
                    next()
                })
            }
            next()
        }
    }

    private func sendData(_ status: Int, _ type: String, _ body: Data, extra: [String: String], keepAlive: Bool) {
        var data = head(status, type: type, length: Int64(body.count), extra: extra, keepAlive: keepAlive)
        data.append(body)
        conn.send(content: data, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            if err != nil || !keepAlive { self.close() } else { self.readHead() }
        })
    }
}
