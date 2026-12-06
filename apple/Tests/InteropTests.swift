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
        let c = PeerClient(peer: peer, clientName: "Swift interop")
        do { try await c.login(pin: "0000"); XCTFail("wrong PIN accepted") } catch let e as PeerError { XCTAssertEqual(e.status, 401) }
        try await c.login(pin: "4321")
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
    }
}
