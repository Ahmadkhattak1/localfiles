import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Persistent settings in UserDefaults.
struct Settings {
    private static let d = UserDefaults.standard

    static var deviceId: String {
        if let id = d.string(forKey: "deviceId") { return id }
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        d.set(id, forKey: "deviceId")
        return id
    }

    static var defaultName: String {
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return UIDevice.current.name // "iPhone" unless the app has the user-assigned-name entitlement
        #endif
    }

    static var deviceName: String {
        get { d.string(forKey: "deviceName").flatMap { $0.isEmpty ? nil : $0 } ?? defaultName }
        set { d.set(newValue, forKey: "deviceName") }
    }

    static var pin: String {
        get {
            if let p = d.string(forKey: "pin") { return p }
            let p = String(format: "%06d", Int.random(in: 0..<1_000_000))
            d.set(p, forKey: "pin")
            return p
        }
        set { d.set(newValue, forKey: "pin") }
    }

    static var sharingEnabled: Bool {
        get { d.bool(forKey: "sharing") }
        set { d.set(newValue, forKey: "sharing") }
    }

    static var allowUploads: Bool {
        get { d.object(forKey: "allowUploads") as? Bool ?? true }
        set { d.set(newValue, forKey: "allowUploads") }
    }

    static var showHidden: Bool {
        get { d.bool(forKey: "showHidden") }
        set { d.set(newValue, forKey: "showHidden") }
    }

    static var sharedFolders: [String] {
        get {
            #if os(macOS)
            return d.stringArray(forKey: "sharedFolders") ?? [FileManager.default.homeDirectoryForCurrentUser.path]
            #else
            return [documentsURL.path]
            #endif
        }
        set { d.set(newValue, forKey: "sharedFolders") }
    }

    static var manualPeers: [String] {
        get { d.stringArray(forKey: "manualPeers") ?? [] }
        set { d.set(newValue, forKey: "manualPeers") }
    }

    static var savedPins: [String: String] {
        get { d.dictionary(forKey: "savedPins") as? [String: String] ?? [:] }
        set { d.set(newValue, forKey: "savedPins") }
    }

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Where downloads are saved: ~/Downloads on Mac, Files › On My iPhone › LocalFiles › Received on iOS.
    static var downloadsURL: URL {
        #if os(macOS)
        let u = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        #else
        let u = documentsURL.appendingPathComponent("Received", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

/// One download or upload shown in the Transfers list.
@MainActor
final class Transfer: ObservableObject, Identifiable {
    enum State { case running, done, failed, cancelled }
    let id = UUID()
    let name: String
    let isDownload: Bool
    let peerName: String
    var localURL: URL?
    let cancelToken = CancelToken()
    @Published var done: Int64 = 0
    @Published var total: Int64 = -1
    @Published var state: State = .running
    @Published var error: String?

    init(name: String, isDownload: Bool, peerName: String, localURL: URL?) {
        self.name = name
        self.isDownload = isDownload
        self.peerName = peerName
        self.localURL = localURL
    }

    var fraction: Double? { total > 0 ? min(1, Double(done) / Double(total)) : nil }
    var title: String { "\(isDownload ? "From" : "To") \(peerName): \(name)" }
    var status: String {
        switch state {
        case .running: return total > 0 ? "\(Fmt.bytes(done)) of \(Fmt.bytes(total))" : Fmt.bytes(done)
        case .done: return isDownload ? "Saved to \(localURL?.path ?? "")" : "Sent · \(Fmt.bytes(done))"
        case .failed: return "Failed: \(error ?? "")"
        case .cancelled: return "Cancelled"
        }
    }
}

/// App-wide state: settings, the local server, discovery and transfers.
@MainActor
final class AppModel: ObservableObject {
    let deviceId = Settings.deviceId
    let discovery: Discovery
    private var server: FileServer?
    /// Signed-in connections to other devices, by device id.
    var clients: [String: PeerClient] = [:]

    @Published var sharing = false
    @Published var serverError: String?
    @Published var port: UInt16 = 0
    @Published var deviceName = Settings.deviceName
    @Published var pin = Settings.pin
    @Published var allowUploads = Settings.allowUploads
    @Published var sharedFolders = Settings.sharedFolders
    @Published var activity: [String] = []
    @Published var connectedClients: [String] = []
    @Published var transfers: [Transfer] = []
    @Published var addresses: [String] = []

    init() {
        discovery = Discovery(selfId: Settings.deviceId)
    }

    func start() {
        discovery.start()
        for m in Settings.manualPeers { Task { _ = await discovery.addManual(m) } }
        if Settings.sharingEnabled { startSharing() }
    }

    /// iOS stops listeners in the background; call when the app becomes active again.
    func resume() {
        discovery.start()
        if Settings.sharingEnabled && (server == nil || !sharing) { startSharing() }
    }

    private func roots() -> [SharedRoot] {
        var used = Set<String>()
        return sharedFolders.enumerated().map { i, path in
            let url = URL(fileURLWithPath: path, isDirectory: true)
            var name = url.lastPathComponent.isEmpty ? path : url.lastPathComponent
            #if os(iOS)
            if i == 0 { name = "LocalFiles (On My iPhone)" }
            #endif
            var unique = name
            var n = 2
            while !used.insert(unique).inserted { unique = "\(name) (\(n))"; n += 1 }
            return SharedRoot(id: "r\(i)", name: unique, url: url)
        }
    }

    func startSharing() {
        serverError = nil
        server?.stop()
        let s = FileServer(deviceId: deviceId, deviceName: deviceName, pin: pin, roots: roots(), allowUploads: allowUploads)
        s.onActivity = { [weak self] m in
            Task { @MainActor in
                guard let self else { return }
                let f = DateFormatter()
                f.dateFormat = "HH:mm"
                self.activity.insert("\(f.string(from: Date()))  \(m)", at: 0)
                if self.activity.count > 100 { self.activity.removeLast() }
                self.connectedClients = self.server?.connectedClients ?? []
            }
        }
        s.onStateChange = { [weak self] ready, err in
            Task { @MainActor in
                guard let self else { return }
                self.sharing = ready
                self.port = s.port
                self.serverError = err.map { "Could not start sharing: \($0)" }
                self.addresses = Discovery.localAddresses()
            }
        }
        server = s
        Settings.sharingEnabled = true
        s.start()
    }

    func stopSharing() {
        server?.stop()
        server = nil
        sharing = false
        connectedClients = []
        Settings.sharingEnabled = false
    }

    func setDeviceName(_ n: String) {
        let t = n.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        deviceName = t
        Settings.deviceName = t
        server?.deviceName = t
    }

    func setPin(_ p: String) {
        pin = p
        Settings.pin = p
        server?.pin = p
        connectedClients = []
    }

    func setAllowUploads(_ v: Bool) {
        allowUploads = v
        Settings.allowUploads = v
        server?.allowUploads = v
    }

    func setSharedFolders(_ f: [String]) {
        sharedFolders = f
        Settings.sharedFolders = f
        server?.roots = roots()
    }

    func addManualPeer(_ address: String) async -> PeerInfo? {
        let info = await discovery.addManual(address)
        let a = address.trimmingCharacters(in: .whitespaces)
        if info != nil, !Settings.manualPeers.contains(a) { Settings.manualPeers.append(a) }
        return info
    }

    func forgetManualPeer(_ p: PeerInfo) {
        Settings.manualPeers.removeAll { $0 == p.address || $0 == p.host }
        discovery.remove(id: p.id)
    }

    // MARK: transfers

    var activeTransfers: Int { transfers.filter { $0.state == .running }.count }

    func clearFinished() { transfers.removeAll { $0.state != .running } }

    private func newTransfer(_ name: String, download: Bool, peer: String, local: URL?) -> Transfer {
        let t = Transfer(name: name, isDownload: download, peerName: peer, localURL: local)
        transfers.insert(t, at: 0)
        return t
    }

    private func run(_ t: Transfer, _ job: () async throws -> Void) async {
        do {
            try await job()
            t.state = .done
        } catch {
            if t.cancelToken.cancelled { t.state = .cancelled } else {
                t.error = error.localizedDescription
                t.state = .failed
            }
        }
        objectWillChange.send()
    }

    private func progressSink(_ t: Transfer, offset: Int64 = 0, total: Int64? = nil) -> (Int64, Int64) -> Void {
        var last = Date.distantPast
        return { done, tot in
            let now = Date()
            guard now.timeIntervalSince(last) > 0.1 || (tot > 0 && done >= tot) else { return }
            last = now
            Task { @MainActor in
                t.done = offset + done
                t.total = total ?? tot
            }
        }
    }

    /// Downloads a remote file or a whole folder into the downloads folder.
    @discardableResult
    func download(_ c: PeerClient, root: String, entry e: RemoteEntry) async -> Transfer {
        let dest = FileServer.freeName(Settings.downloadsURL, e.name)
        let t = newTransfer(e.dir ? e.name + "/" : e.name, download: true, peer: c.peer.name, local: dest)
        await run(t) {
            if !e.dir {
                try await c.download(root: root, path: e.path, to: dest, cancel: t.cancelToken, progress: progressSink(t))
                return
            }
            var files: [RemoteEntry] = []
            var queue = [e.path]
            while !queue.isEmpty {
                let d = queue.removeFirst()
                try FileManager.default.createDirectory(at: dest.appendingPathComponent(Self.relUnder(e.path, d)),
                                                        withIntermediateDirectories: true)
                for x in try await c.list(root: root, path: d) {
                    if x.dir { queue.append(x.path) } else { files.append(x) }
                }
                if t.cancelToken.cancelled { throw CancellationError() }
            }
            let total = files.reduce(Int64(0)) { $0 + $1.size }
            var before: Int64 = 0
            for f in files {
                try await c.download(root: root, path: f.path, to: dest.appendingPathComponent(Self.relUnder(e.path, f.path)),
                                     cancel: t.cancelToken, progress: progressSink(t, offset: before, total: total))
                before += f.size
            }
            t.done = total
            t.total = total
        }
        return t
    }

    private static func relUnder(_ base: String, _ full: String) -> String {
        full.count > base.count ? String(full.dropFirst(base.count + 1)) : ""
    }

    /// Uploads local files and folders into a remote folder.
    @discardableResult
    func upload(_ c: PeerClient, root: String, dir: String, urls: [URL]) async -> [Transfer] {
        await withTaskGroup(of: Transfer.self) { group in
            for u in urls {
                group.addTask { @MainActor in
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
                    return isDir.boolValue ? await self.uploadFolder(c, root: root, dir: dir, local: u)
                        : await self.uploadFile(c, root: root, dir: dir, local: u)
                }
            }
            var out: [Transfer] = []
            for await t in group { out.append(t) }
            return out
        }
    }

    private func uploadFile(_ c: PeerClient, root: String, dir: String, local: URL) async -> Transfer {
        let t = newTransfer(local.lastPathComponent, download: false, peer: c.peer.name, local: local)
        await run(t) {
            let scoped = local.startAccessingSecurityScopedResource()
            defer { if scoped { local.stopAccessingSecurityScopedResource() } }
            try await c.upload(root: root, dir: dir, file: local, cancel: t.cancelToken, progress: progressSink(t))
        }
        return t
    }

    private func uploadFolder(_ c: PeerClient, root: String, dir: String, local: URL) async -> Transfer {
        let name = local.lastPathComponent
        let t = newTransfer(name + "/", download: false, peer: c.peer.name, local: local)
        await run(t) {
            let scoped = local.startAccessingSecurityScopedResource()
            defer { if scoped { local.stopAccessingSecurityScopedResource() } }
            var top = ""
            for i in 0..<100 {
                do { top = try await c.mkdir(root: root, path: dir, name: i == 0 ? name : "\(name) (\(i))"); break } catch let e as PeerError where e.status == 409 {
                    continue
                }
            }
            var files: [URL] = []
            let en = FileManager.default.enumerator(at: local, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
            while let u = en?.nextObject() as? URL {
                if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { files.append(u) }
            }
            func size(_ u: URL) -> Int64 { Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            let total = files.reduce(Int64(0)) { $0 + size($1) }
            var made = Set<String>()
            var before: Int64 = 0
            let baseCount = local.standardizedFileURL.pathComponents.count
            for f in files {
                let relDirs = f.deletingLastPathComponent().standardizedFileURL.pathComponents.dropFirst(baseCount)
                var remote = top
                for part in relDirs {
                    let next = Fmt.joinRel(remote, part)
                    if made.insert(next).inserted {
                        do { try await c.mkdir(root: root, path: remote, name: part) } catch let e as PeerError where e.status == 409 {}
                    }
                    remote = next
                }
                try await c.upload(root: root, dir: remote, file: f, cancel: t.cancelToken,
                                   progress: progressSink(t, offset: before, total: total))
                before += size(f)
            }
            t.done = total
            t.total = total
        }
        return t
    }
}
