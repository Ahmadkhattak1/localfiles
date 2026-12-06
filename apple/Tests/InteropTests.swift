import XCTest

/// Talks to the Windows (C#) server implementation, started by CI with:
///   localfiles-server <folder containing hello.txt> 4321 <port>
/// Skipped unless LF_INTEROP_PORT is set.
final class InteropTests: XCTestCase {
    func testSwiftClientAgainstCSharpServer() async throws {
        guard let p = ProcessInfo.processInfo.environment["LF_INTEROP_PORT"], let port = Int(p) else {
            throw XCTSkip("LF_INTEROP_PORT not set")
        }
        let info = await PeerClient.probe(host: "127.0.0.1", port: port)
        let peer = try XCTUnwrap(info)
        XCTAssertEqual(peer.fingerprint.count, 64)
        let c = PeerClient(peer: peer, clientName: "Swift interop", clientId: "swift-interop")
        do { try await c.login(pin: "0000"); XCTFail("wrong PIN accepted") } catch let e as PeerError { XCTAssertEqual(e.status, 401) }
        let key = try await c.login(pin: "4321", remember: true)
        XCTAssertEqual(c.fingerprint, peer.fingerprint)
        let trusted = PeerClient(peer: peer, clientName: "Swift interop", clientId: "swift-interop", pinnedFingerprint: peer.fingerprint)
        try await trusted.login(deviceKey: try XCTUnwrap(key))
        let roots = try await c.roots()
        let root = try XCTUnwrap(roots.roots.first).id
        let list = try await c.list(root: root, path: "")
        XCTAssertTrue(list.contains { $0.name == "hello.txt" })

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("interop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let dest = tmp.appendingPathComponent("hello.txt")
        try await c.download(root: root, path: "hello.txt", to: dest) { _, _ in }
        XCTAssertEqual(try String(contentsOf: dest), "hello from windows\n")

        let up = tmp.appendingPathComponent("from mac + more.bin")
        try Data(repeating: 9, count: 2_000_000).write(to: up)
        let name = try await c.upload(root: root, dir: "", file: up) { _, _ in }
        XCTAssertEqual(name, "from mac + more.bin")
        let back = tmp.appendingPathComponent("back.bin")
        try await c.download(root: root, path: name, to: back) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: back).count, 2_000_000)

        try await c.mkdir(root: root, path: "", name: "Ünïcode folder")
        let s = try await c.search(root: root, path: "", query: "ünïcode")
        XCTAssertEqual(s.results.first?.name, "Ünïcode folder")

        // Chunked, resumable upload and manifest/delete against the C# server.
        let big = tmp.appendingPathComponent("big.bin")
        try Data(repeating: 3, count: 12_000_000).write(to: big)
        let bn = try await c.upload(root: root, dir: "", file: big) { _, _ in }
        XCTAssertEqual(bn, "big.bin")
        let m = try await c.manifest(root: root, path: "")
        XCTAssertTrue(m.entries.contains { $0.path == "big.bin" && $0.size == 12_000_000 })
        try await c.delete(root: root, path: "big.bin")
        let text = try await c.clipboard()
        XCTAssertEqual(text, "hello from the CLI")
    }
}
