import XCTest

/// End-to-end tests: a real TLS FileServer on localhost, driven by PeerClient.
final class ServerTests: XCTestCase {
    var tmp: URL!
    var shared: URL!
    var ro: URL!
    var server: FileServer!
    var peer: PeerInfo!
    var clip = "server clip"

    static let identity: (identity: SecIdentity, cert: Data, fingerprint: String) = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lf-test-identity.json")
        return try! Identity.loadOrCreate(at: url, deviceId: "dev-1")
    }()

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lf-\(UUID().uuidString)")
        shared = tmp.appendingPathComponent("shared")
        ro = tmp.appendingPathComponent("ro")
        let deep = shared.appendingPathComponent("docs/deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ro, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: ro.appendingPathComponent("keep.txt"))
        try Data("hello world".utf8).write(to: shared.appendingPathComponent("hello.txt"))
        try Data((0..<300_000).map { UInt8($0 % 251) }).write(to: deep.appendingPathComponent("Report Final.pdf"))
        try Data("nope".utf8).write(to: tmp.appendingPathComponent("secret.txt"))
        server = FileServer(deviceId: "dev-1", deviceName: "Test Mac", pin: "1234",
                            roots: [SharedRoot(id: "r0", name: "Shared", url: shared),
                                    SharedRoot(id: "r1", name: "Read only", url: ro, readOnly: true)],
                            identity: Self.identity.identity, fingerprint: Self.identity.fingerprint)
        server.uploadTempDir = tmp.appendingPathComponent("uploads")
        server.clipboardRead = { [unowned self] in self.clip }
        server.clipboardWrite = { [unowned self] t in self.clip = t; return true }
        let ready = expectation(description: "ready")
        server.onStateChange = { ok, _ in if ok { ready.fulfill() } }
        server.start(port: 0)
        await fulfillment(of: [ready], timeout: 5)
        peer = PeerInfo(id: "dev-1", name: "Test Mac", platform: "macos", host: "127.0.0.1", port: Int(server.port),
                        features: ["thumb", "resume", "manifest", "delete", "clipboard"])
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: tmp)
    }

    func status(_ block: () async throws -> Void) async -> Int {
        do { try await block(); return 200 } catch let e as PeerError { return e.status } catch { return -1 }
    }

    func signedIn() async throws -> PeerClient {
        let c = PeerClient(peer: peer, clientName: "Win", clientId: "client-1")
        try await c.login(pin: "1234")
        return c
    }

    func testCertificateAndProbe() async throws {
        XCTAssertEqual(Self.identity.fingerprint.count, 64)
        XCTAssertNotNil(SecCertificateCreateWithData(nil, Self.identity.cert as CFData))
        let info = await PeerClient.probe(host: "127.0.0.1", port: peer.port)
        XCTAssertEqual(info?.name, "Test Mac")
        XCTAssertEqual(info?.fingerprint, Self.identity.fingerprint)
        XCTAssertTrue(info?.has("resume") ?? false)
    }

    func testPinRequired() async throws {
        let c = PeerClient(peer: peer, clientName: "Win", clientId: "client-1")
        let s1 = await status { _ = try await c.roots() }
        XCTAssertEqual(s1, 401)
        let s2 = await status { try await c.login(pin: "0000") }
        XCTAssertEqual(s2, 401)
        try await c.login(pin: "1234")
        let r = try await c.roots()
        XCTAssertEqual(r.roots.map(\.name), ["Shared", "Read only"])
        XCTAssertEqual(r.roots.map(\.readOnly), [false, true])
        XCTAssertEqual(c.fingerprint, Self.identity.fingerprint)
    }

    func testWrongPinnedFingerprintIsRefused() async {
        let c = PeerClient(peer: peer, clientName: "Win", clientId: "client-1", pinnedFingerprint: String(repeating: "a", count: 64))
        let s = await status { try await c.login(pin: "1234") }
        XCTAssertEqual(s, 495)
    }

    func testTrustedDevice() async throws {
        let c = PeerClient(peer: peer, clientName: "Win", clientId: "client-1")
        let key = try await c.login(pin: "1234", remember: true)
        XCTAssertEqual(key?.count, 64)
        XCTAssertEqual(server.trustedDevices.map(\.clientId), ["client-1"])
        server.pin = "9999"
        let c2 = PeerClient(peer: peer, clientName: "Win", clientId: "client-1", pinnedFingerprint: Self.identity.fingerprint)
        try await c2.login(deviceKey: key!)
        _ = try await c2.roots()
        let evil = PeerClient(peer: peer, clientName: "Evil", clientId: "client-2")
        let s = await status { try await evil.login(deviceKey: key!) }
        XCTAssertEqual(s, 401)
        server.removeTrusted("client-1")
        let s2 = await status { _ = try await c2.roots() }
        XCTAssertEqual(s2, 401)
    }

    func testLockout() async {
        let c = PeerClient(peer: peer, clientName: "Bad")
        for _ in 0..<5 { _ = await status { try await c.login(pin: "9999") } }
        let s = await status { try await c.login(pin: "1234") }
        XCTAssertEqual(s, 429)
    }

    func testListSearchDownloadUpload() async throws {
        let c = try await signedIn()
        let top = try await c.list(root: "r0", path: "")
        XCTAssertEqual(Set(top.map(\.name)), ["hello.txt", "docs"])
        let deep = try await c.list(root: "r0", path: "docs/deep")
        XCTAssertEqual(deep.first?.path, "docs/deep/Report Final.pdf")
        XCTAssertEqual(deep.first?.size, 300_000)
        let s = try await c.search(root: "r0", path: "", query: "report")
        XCTAssertEqual(s.results.map(\.path), ["docs/deep/Report Final.pdf"])

        let dest = tmp.appendingPathComponent("out/r.pdf")
        try await c.download(root: "r0", path: "docs/deep/Report Final.pdf", to: dest) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: dest), try Data(contentsOf: shared.appendingPathComponent("docs/deep/Report Final.pdf")))

        let up = tmp.appendingPathComponent("up.bin")
        try Data(repeating: 1, count: 123_456).write(to: up)
        let n1 = try await c.upload(root: "r0", dir: "docs", file: up) { _, _ in }
        let n2 = try await c.upload(root: "r0", dir: "docs", file: up) { _, _ in }
        XCTAssertEqual(n1, "up.bin")
        XCTAssertEqual(n2, "up (1).bin")
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("docs/up (1).bin")).count, 123_456)

        try await c.mkdir(root: "r0", path: "", name: "New")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.appendingPathComponent("New").path, isDirectory: &isDir) && isDir.boolValue)
        let again = await status { try await c.mkdir(root: "r0", path: "", name: "New") }
        XCTAssertEqual(again, 409)
    }

    func testRangeRequests() async throws {
        let c = try await signedIn()
        var req = URLRequest(url: URL(string: "https://127.0.0.1:\(peer.port)/api/file?root=r0&path=hello.txt&t=\(c.token!)")!)
        req.setValue("bytes=6-", forHTTPHeaderField: "Range")
        let s = URLSession(configuration: .ephemeral, delegate: PinningDelegate(pinned: nil), delegateQueue: nil)
        let (data, res) = try await s.data(for: req)
        let http = res as! HTTPURLResponse
        XCTAssertEqual(http.statusCode, 206)
        XCTAssertEqual(String(data: data, encoding: .utf8), "world")
        XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Range"), "bytes 6-10/11")
        req.setValue("bytes=50-", forHTTPHeaderField: "Range")
        let (_, res2) = try await s.data(for: req)
        XCTAssertEqual((res2 as! HTTPURLResponse).statusCode, 416)
        req.setValue("\"1-1\"", forHTTPHeaderField: "If-Range")
        req.setValue("bytes=6-", forHTTPHeaderField: "Range")
        let (data3, res3) = try await s.data(for: req)
        XCTAssertEqual((res3 as! HTTPURLResponse).statusCode, 200)
        XCTAssertEqual(data3.count, 11)
    }

    func testChunkedUploadAndOverwrite() async throws {
        let c = try await signedIn()
        let big = tmp.appendingPathComponent("big.bin")
        let data = Data((0..<20_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try data.write(to: big)
        let when = Date(timeIntervalSince1970: 1_577_934_245)
        try FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: big.path)
        let n = try await c.upload(root: "r0", dir: "docs", file: big) { _, _ in }
        XCTAssertEqual(n, "big.bin")
        let saved = shared.appendingPathComponent("docs/big.bin")
        XCTAssertEqual(try Data(contentsOf: saved), data)
        let m = try FileManager.default.attributesOfItem(atPath: saved.path)[.modificationDate] as! Date
        XCTAssertEqual(m.timeIntervalSince1970, when.timeIntervalSince1970, accuracy: 1)
        try data.prefix(9_000_000).write(to: big)
        let n2 = try await c.upload(root: "r0", dir: "docs", file: big, overwrite: true) { _, _ in }
        XCTAssertEqual(n2, "big.bin")
        XCTAssertEqual(try Data(contentsOf: saved).count, 9_000_000)
    }

    func testReadOnlyRoot() async throws {
        let c = try await signedIn()
        let up = tmp.appendingPathComponent("u.txt")
        try Data("x".utf8).write(to: up)
        let a = await status { try await c.upload(root: "r1", dir: "", file: up) { _, _ in } }
        XCTAssertEqual(a, 403)
        let b = await status { try await c.mkdir(root: "r1", path: "", name: "d") }
        XCTAssertEqual(b, 403)
        let d = await status { try await c.delete(root: "r1", path: "keep.txt") }
        XCTAssertEqual(d, 403)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ro.appendingPathComponent("keep.txt").path))
    }

    func testManifestDeleteClipboard() async throws {
        let c = try await signedIn()
        try Data("x".utf8).write(to: shared.appendingPathComponent(".hidden"))
        let m = try await c.manifest(root: "r0", path: "")
        XCTAssertEqual(m.entries.map(\.path).sorted(), ["docs", "docs/deep", "docs/deep/Report Final.pdf", "hello.txt"])
        let s = await status { try await c.delete(root: "r0", path: "") }
        XCTAssertEqual(s, 400)
        try await c.delete(root: "r0", path: "hello.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("hello.txt").path))

        let off = await status { _ = try await c.clipboard() }
        XCTAssertEqual(off, 403)
        server.clipboardEnabled = true
        let text = try await c.clipboard()
        XCTAssertEqual(text, "server clip")
        try await c.setClipboard("from client ✓")
        XCTAssertEqual(clip, "from client ✓")
    }

    func testRefusesEscapes() async throws {
        let c = try await signedIn()
        let a = await status { _ = try await c.list(root: "r0", path: "..") }
        XCTAssertEqual(a, 400)
        let b = await status { try await c.download(root: "r0", path: "../secret.txt", to: self.tmp.appendingPathComponent("x")) { _, _ in } }
        XCTAssertNotEqual(b, 200)
        try FileManager.default.createSymbolicLink(at: shared.appendingPathComponent("escape"), withDestinationURL: tmp)
        let d = await status { _ = try await c.list(root: "r0", path: "escape") }
        XCTAssertEqual(d, 403)
    }

    func testPinChangeSignsOut() async throws {
        let c = try await signedIn()
        server.pin = "5678"
        let s = await status { _ = try await c.roots() }
        XCTAssertEqual(s, 401)
    }

    func testSyncTwoWay() async throws {
        let c = try await signedIn()
        let local = tmp.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: local.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: local.appendingPathComponent("sub/mine.txt"))
        var pair = SyncPair(localPath: local.path, peerId: "dev-1", peerName: "Test Mac", root: "r0", rootName: "Shared", remotePath: "docs")
        let state = tmp.appendingPathComponent("state.json")
        func run() async throws -> SyncSummary {
            let s = try await SyncEngine.run(pair, client: c, statePath: state)
            pair.lastSync = Date()
            return s
        }
        let s1 = try await run()
        XCTAssertEqual(s1.uploaded, 1)
        XCTAssertEqual(s1.downloaded, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.appendingPathComponent("docs/sub/mine.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: local.appendingPathComponent("deep/Report Final.pdf").path))
        let s2 = try await run()
        XCTAssertEqual(s2.description, "Up to date")

        let remoteMine = shared.appendingPathComponent("docs/sub/mine.txt")
        try Data("changed remotely".utf8).write(to: remoteMine)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: remoteMine.path)
        try FileManager.default.removeItem(at: local.appendingPathComponent("deep/Report Final.pdf"))
        let s3 = try await run()
        XCTAssertEqual(s3.downloaded, 1)
        XCTAssertEqual(s3.deleted, 1)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("sub/mine.txt")), "changed remotely")
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("docs/deep/Report Final.pdf").path))

        try Data("local edit".utf8).write(to: local.appendingPathComponent("sub/mine.txt"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: local.appendingPathComponent("sub/mine.txt").path)
        try Data("remote edit!".utf8).write(to: remoteMine)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(180)], ofItemAtPath: remoteMine.path)
        let s4 = try await run()
        XCTAssertEqual(s4.conflicts, 1)
        XCTAssertEqual(try String(contentsOf: remoteMine), "local edit")
        let copies = try FileManager.default.contentsOfDirectory(atPath: local.appendingPathComponent("sub").path).filter { $0.hasPrefix("mine (conflict") }
        XCTAssertEqual(copies.count, 1)
        let s5 = try await run()
        XCTAssertEqual(s5.uploaded, 1)
        let s6 = try await run()
        XCTAssertEqual(s6.description, "Up to date")
    }
}
