import XCTest

/// End-to-end tests: a real FileServer on localhost, driven by PeerClient.
final class ServerTests: XCTestCase {
    var tmp: URL!
    var shared: URL!
    var server: FileServer!
    var peer: PeerInfo!

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lf-\(UUID().uuidString)")
        shared = tmp.appendingPathComponent("shared")
        let deep = shared.appendingPathComponent("docs/deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("hello world".utf8).write(to: shared.appendingPathComponent("hello.txt"))
        try Data(repeating: 7, count: 300_000).write(to: deep.appendingPathComponent("Report Final.pdf"))
        try Data("nope".utf8).write(to: tmp.appendingPathComponent("secret.txt"))
        server = FileServer(deviceId: "dev-1", deviceName: "Test Mac", pin: "1234",
                            roots: [SharedRoot(id: "r0", name: "Shared", url: shared)], allowUploads: true)
        let ready = expectation(description: "ready")
        server.onStateChange = { ok, _ in if ok { ready.fulfill() } }
        server.start(port: 0)
        await fulfillment(of: [ready], timeout: 5)
        peer = PeerInfo(id: "dev-1", name: "Test Mac", platform: "macos", host: "127.0.0.1", port: Int(server.port))
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: tmp)
    }

    func status(_ block: () async throws -> Void) async -> Int {
        do { try await block(); return 200 } catch let e as PeerError { return e.status } catch { return -1 }
    }

    func testProbe() async {
        let info = await PeerClient.probe(host: "127.0.0.1", port: peer.port)
        XCTAssertEqual(info?.name, "Test Mac")
    }

    func testPinRequired() async throws {
        let c = PeerClient(peer: peer, clientName: "Win")
        let s1 = await status { _ = try await c.roots() }
        XCTAssertEqual(s1, 401)
        let s2 = await status { try await c.login(pin: "0000") }
        XCTAssertEqual(s2, 401)
        try await c.login(pin: "1234")
        let r = try await c.roots()
        XCTAssertEqual(r.roots.map(\.name), ["Shared"])
    }

    func testLockout() async {
        let c = PeerClient(peer: peer, clientName: "Bad")
        for _ in 0..<5 { _ = await status { try await c.login(pin: "9999") } }
        let s = await status { try await c.login(pin: "1234") }
        XCTAssertEqual(s, 429)
    }

    func testListSearchDownloadUpload() async throws {
        let c = PeerClient(peer: peer, clientName: "Win")
        try await c.login(pin: "1234")
        let top = try await c.list(root: "r0", path: "")
        XCTAssertEqual(Set(top.map(\.name)), ["hello.txt", "docs"])
        let deep = try await c.list(root: "r0", path: "docs/deep")
        XCTAssertEqual(deep.first?.path, "docs/deep/Report Final.pdf")
        XCTAssertEqual(deep.first?.size, 300_000)
        let s = try await c.search(root: "r0", path: "", query: "report")
        XCTAssertEqual(s.results.map(\.path), ["docs/deep/Report Final.pdf"])

        let dest = tmp.appendingPathComponent("out/r.pdf")
        try await c.download(root: "r0", path: "docs/deep/Report Final.pdf", to: dest) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: dest).count, 300_000)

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

    func testRefusesEscapes() async throws {
        let c = PeerClient(peer: peer, clientName: "Win")
        try await c.login(pin: "1234")
        let a = await status { _ = try await c.list(root: "r0", path: "..") }
        XCTAssertEqual(a, 400)
        let b = await status { try await c.download(root: "r0", path: "../secret.txt", to: self.tmp.appendingPathComponent("x")) { _, _ in } }
        XCTAssertNotEqual(b, 200)
        try FileManager.default.createSymbolicLink(at: shared.appendingPathComponent("escape"), withDestinationURL: tmp)
        let d = await status { _ = try await c.list(root: "r0", path: "escape") }
        XCTAssertEqual(d, 403)
    }

    func testPinChangeSignsOut() async throws {
        let c = PeerClient(peer: peer, clientName: "Win")
        try await c.login(pin: "1234")
        server.pin = "5678"
        let s = await status { _ = try await c.roots() }
        XCTAssertEqual(s, 401)
    }
}
