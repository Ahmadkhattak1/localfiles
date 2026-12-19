import Foundation
import Security
import SwiftUI
#if os(macOS)
import AppKit
#endif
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

    static var clipboardEnabled: Bool {
        get { d.bool(forKey: "clipboardEnabled") }
        set { d.set(newValue, forKey: "clipboardEnabled") }
    }

    static var readOnlyFolders: [String] {
        get { d.stringArray(forKey: "readOnlyFolders") ?? [] }
        set { d.set(newValue, forKey: "readOnlyFolders") }
    }

    private static func load<T: Decodable>(_ key: String, _ fallback: T) -> T {
        guard let data = d.data(forKey: key), let v = try? JSONDecoder().decode(T.self, from: data) else { return fallback }
        return v
    }

    private static func save<T: Encodable>(_ key: String, _ v: T) {
        if let data = try? JSONEncoder().encode(v) { d.set(data, forKey: key) }
    }

    /// Devices that may sign in here without the PIN.
    static var trustedDevices: [TrustedDevice] {
        get { load("trustedDevices", []) }
        set { save("trustedDevices", newValue) }
    }

    /// Devices we signed in to with "trust", by device id.
    static var savedPeers: [String: SavedPeer] {
        get { load("savedPeers", [:]) }
        set { save("savedPeers", newValue) }
    }

    static var syncPairs: [SyncPair] {
        get { load("syncPairs", []) }
        set { save("syncPairs", newValue) }
    }

    /// iPhone: also put photos and videos other devices send here into the Photos library.
    static var saveReceivedToPhotos: Bool {
        get { d.object(forKey: "saveReceivedToPhotos") as? Bool ?? true }
        set { d.set(newValue, forKey: "saveReceivedToPhotos") }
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
    /// Who started it: this device, or another device downloading from / sending to this one.
    enum Origin { case here, peerDownloading, peerSent }
    let id = UUID()
    let name: String
    let isDownload: Bool
    let peerName: String
    let origin: Origin
    var localURL: URL?
    let cancelToken = CancelToken()
    @Published var done: Int64 = 0
    @Published var total: Int64 = -1
    @Published var state: State = .running
    @Published var error: String?

    init(name: String, isDownload: Bool, peerName: String, localURL: URL?, origin: Origin = .here) {
        self.name = name
        self.isDownload = isDownload
        self.peerName = peerName
        self.localURL = localURL
        self.origin = origin
    }

    var fraction: Double? { total > 0 ? min(1, Double(done) / Double(total)) : nil }
    var title: String { "\(isDownload ? "From" : "To") \(peerName): \(name)" }
    var status: String {
        switch (state, origin) {
        case (.running, .peerDownloading):
            return "\(peerName) is downloading it · " + (total > 0 ? "\(Fmt.bytes(done)) of \(Fmt.bytes(total))" : Fmt.bytes(done))
        case (.running, .peerSent):
            return "Receiving from \(peerName) · " + (total > 0 ? "\(Fmt.bytes(done)) of \(Fmt.bytes(total))" : Fmt.bytes(done))
        case (.running, _): return total > 0 ? "\(Fmt.bytes(done)) of \(Fmt.bytes(total))" : Fmt.bytes(done)
        case (.done, .peerDownloading): return "\(peerName) downloaded it · \(Fmt.bytes(total))"
        case (.done, .peerSent):
            #if os(iOS)
            return "Received · in Files › On My \(deviceKind) › LocalFiles"
            #else
            return "Received · saved to \(localURL?.path ?? "")"
            #endif
        case (.done, _): return isDownload ? "Saved to \(localURL?.path ?? "")" : "Sent · \(Fmt.bytes(done))"
        case (.failed, _): return "Failed: \(error ?? "")"
        case (.cancelled, .peerDownloading): return "\(peerName) stopped downloading"
        case (.cancelled, _): return "Cancelled"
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
    @Published var clipboardEnabled = Settings.clipboardEnabled
    @Published var readOnlyFolders = Settings.readOnlyFolders
    @Published var trusted = Settings.trustedDevices
    @Published var savedPeers = Settings.savedPeers
    @Published var syncPairs = Settings.syncPairs
    @Published var syncing = false
    /// Files handed to the app (Share menu, Services, Open With) waiting for the user to pick a device.
    @Published var pendingSend: [URL] = []
    @Published var sharedFolders = Settings.sharedFolders
    @Published var activity: [String] = []
    @Published var connectedClients: [String] = []
    @Published var transfers: [Transfer] = []
    @Published var addresses: [String] = []
    /// Devices this one is signed in to right now (checked every 15 s).
    @Published var connectedTo: Set<String> = []
    /// Devices signed in to this one right now.
    @Published var connectedFrom: [FileServer.ActiveClient] = []
    /// A folder handed over by Finder's Services › Sync with LocalFiles, waiting for a device to be picked.
    @Published var pendingSyncFolder: URL?
    /// Bumped whenever files in this device's shared folders change (added, received, removed).
    @Published var filesVersion = 0
    /// Short note about files that just arrived from another device, shown as a banner.
    @Published var arrivalNote: String?
    /// Photos and files being copied into the shared folder: (done, total).
    @Published var importProgress: (done: Int, total: Int)?
    /// Files added in this session, by path, so the list can mark them as new.
    @Published var recentlyAdded: Set<String> = []
    private var servedRows: [String: Transfer] = [:]
    private var incomingRows: [String: Transfer] = [:]
    private var workTimer: Timer?
    private var arrivals: [String] = []
    private var arrivalClear: Task<Void, Never>?
    #if os(iOS)
    let keeper = BackgroundKeeper()
    #endif
    /// Set to switch the main window to a tab (e.g. "View in Transfers" from a device window).
    @Published var requestedTab: AppTab?
    private var peerClipboard: [String: Bool] = [:]
    /// Why a trusted device on the network isn't connected, by device id.
    @Published var linkErrors: [String: String] = [:]
    private var linkTimer: Timer?
    private var linking = false
    #if os(macOS)
    private var clipTimer: Timer?
    private var clipChangeCount = NSPasteboard.general.changeCount
    private var lastClip: String?
    #endif

    init() {
        discovery = Discovery(selfId: Settings.deviceId)
    }

    private var identity: (identity: SecIdentity, cert: Data, fingerprint: String)?
    private var syncTimer: Timer?

    func start() {
        discovery.start()
        for m in Settings.manualPeers { Task { _ = await discovery.addManual(m) } }
        if Settings.sharingEnabled { startSharing() }
        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.syncAll() }
        }
        Task { try? await Task.sleep(nanoseconds: 8_000_000_000); await syncAll() }
        linkTimer?.invalidate()
        linkTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.maintainLinks() }
        }
        Task { try? await Task.sleep(nanoseconds: 2_000_000_000); await maintainLinks() }
        workTimer?.invalidate()
        workTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.trackWork() }
        }
        #if os(iOS)
        collectShareInbox()
        try? FileManager.default.removeItem(at: Self.outboxURL)
        keeper.onExpire = { [weak self] in self?.cancelRunning() }
        #endif
        #if os(macOS)
        clipTimer?.invalidate()
        clipTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkClipboard() }
        }
        #endif
    }

    // MARK: connections and clipboard
    // The app stays signed in to every trusted device on the network. That keeps "Connected"
    // honest (a check-in every 15 s) and lets copied text go across instantly.

    func maintainLinks() async {
        guard !linking else { return }
        linking = true
        defer {
            linking = false
            connectedTo = Set(clients.keys)
            connectedFrom = server?.activeClients() ?? []
            connectedClients = server?.connectedClients ?? []
        }
        let peers = discovery.peers
        // Drop sessions to devices that left the network.
        for id in clients.keys where !peers.contains(where: { $0.id == id }) { clients[id] = nil; peerClipboard[id] = nil }
        for p in peers {
            var c = clients[p.id]
            if let existing = c, existing.peer.host != p.host || existing.peer.port != p.port { clients[p.id] = nil; c = nil }
            if c == nil {
                guard savedPeers[p.id] != nil else { linkErrors[p.id] = nil; continue }
                do { c = try await connectSilently(p) } catch {
                    linkErrors[p.id] = "Can't connect: check that it's on and its firewall allows LocalFiles"
                    continue
                }
                if c == nil { linkErrors[p.id] = "Can't sign in: open it once and enter its PIN"; continue }
            }
            guard let c else { continue }
            do {
                let (_, clip) = try await c.roots() // also the check-in
                peerClipboard[p.id] = clip
                linkErrors[p.id] = nil
            } catch {
                clients[p.id] = nil
                peerClipboard[p.id] = nil
                linkErrors[p.id] = "Can't connect: check that it's on and its firewall allows LocalFiles"
            }
        }
    }

    var clipboardTargets: Int { clients.keys.filter { peerClipboard[$0] == true }.count }

    #if os(macOS)
    private func checkClipboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != clipChangeCount else { return }
        clipChangeCount = pb.changeCount
        guard clipboardEnabled, let text = pb.string(forType: .string), !text.isEmpty else { return }
        guard text != lastClip, text != Clip.lastFromRemote, text.utf8.count <= 1 << 20 else { lastClip = text; return }
        lastClip = text
        for (id, c) in clients where peerClipboard[id] == true {
            Task { try? await c.setClipboard(text) }
        }
    }
    #endif

    // MARK: quick sync (Finder › Services › Sync with LocalFiles)

    static let syncFolderName = "LocalFiles Sync"

    /// Creates "LocalFiles Sync/<folder>" on the device and keeps it in step with the local folder.
    func quickSync(_ local: URL, with c: PeerClient) async throws {
        let path = local.standardizedFileURL.path
        if syncPairs.contains(where: { $0.localPath == path }) { throw PeerError(status: 0, message: "That folder is already being synced.") }
        guard savedPeers[c.peer.id] != nil else {
            throw PeerError(status: 0, message: "To sync, \(c.peer.name) has to trust this device. Try again and turn on \"Trust this device\" when it asks for the PIN.")
        }
        let (roots, _) = try await c.roots()
        guard let root = roots.first(where: { !$0.readOnly }) else {
            throw PeerError(status: 0, message: "\(c.peer.name) has no shared folder that accepts changes (they're all read-only).")
        }
        do { _ = try await c.mkdir(root: root.id, path: "", name: Self.syncFolderName) } catch let e as PeerError where e.status == 409 {}
        let name = local.lastPathComponent.isEmpty ? "Folder" : local.lastPathComponent
        var remote: String
        do { remote = try await c.mkdir(root: root.id, path: Self.syncFolderName, name: name) } catch let e as PeerError where e.status == 409 {
            remote = "\(Self.syncFolderName)/\(name)"
        }
        remote = remote.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        addSyncPair(SyncPair(localPath: path, peerId: c.peer.id, peerName: c.peer.name, root: root.id, rootName: root.name, remotePath: remote))
    }

    /// iOS stops listeners in the background; call when the app becomes active again.
    func resume() {
        #if os(iOS)
        collectShareInbox()
        #endif
        discovery.start()
        if Settings.sharingEnabled && (server == nil || !sharing) { startSharing() }
    }

    private func roots() -> [SharedRoot] {
        var used = Set<String>()
        return sharedFolders.enumerated().map { i, path in
            let url = URL(fileURLWithPath: path, isDirectory: true)
            var name = url.lastPathComponent.isEmpty ? path : url.lastPathComponent
            #if os(iOS)
            if i == 0 { name = "LocalFiles (On My \(deviceKind))" }
            #endif
            var unique = name
            var n = 2
            while !used.insert(unique).inserted { unique = "\(name) (\(n))"; n += 1 }
            return SharedRoot(id: "r\(i)", name: unique, url: url, readOnly: readOnlyFolders.contains(path))
        }
    }

    func startSharing() {
        serverError = nil
        server?.stop()
        if identity == nil {
            do { identity = try Identity.loadOrCreate(deviceId: deviceId) } catch {
                serverError = "Could not create this device's certificate: \(error.localizedDescription)"
                return
            }
        }
        let s = FileServer(deviceId: deviceId, deviceName: deviceName, pin: pin, roots: roots(),
                           identity: identity!.identity, fingerprint: identity!.fingerprint)
        s.trustedDevices = trusted
        s.clipboardEnabled = clipboardEnabled
        s.clipboardRead = Clip.read
        s.clipboardWrite = Clip.write
        s.onTrustedChange = { [weak self, weak s] in
            Task { @MainActor in
                guard let self, let s else { return }
                self.trusted = s.trustedDevices
                Settings.trustedDevices = self.trusted
            }
        }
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
        s.onReceived = { [weak self] client, file in
            Task { @MainActor in self?.received(file, from: client) }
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

    func setClipboardEnabled(_ v: Bool) {
        clipboardEnabled = v
        Settings.clipboardEnabled = v
        server?.clipboardEnabled = v
    }

    func setReadOnly(_ folder: String, _ v: Bool) {
        readOnlyFolders.removeAll { $0 == folder }
        if v { readOnlyFolders.append(folder) }
        Settings.readOnlyFolders = readOnlyFolders
        server?.roots = roots()
    }

    func removeTrusted(_ clientId: String) {
        server?.removeTrusted(clientId)
        trusted.removeAll { $0.clientId == clientId }
        Settings.trustedDevices = trusted
    }

    // MARK: signing in to other devices

    /// Signs in with the saved device key, if this device trusts us. Returns nil if there's no key.
    /// Throws PeerError 495 if the device's identity changed.
    func connectSilently(_ p: PeerInfo) async throws -> PeerClient? {
        guard let saved = savedPeers[p.id] else { return nil }
        let c = PeerClient(peer: p, clientName: deviceName, clientId: deviceId, pinnedFingerprint: saved.fingerprint)
        do {
            try await c.login(deviceKey: saved.deviceKey)
            clients[p.id] = c
            return c
        } catch let e as PeerError where e.status == 401 {
            forgetSavedPeer(p.id)
            return nil
        }
    }

    /// Signs in with the PIN (and, with remember, saves the key so next time needs no PIN).
    func login(_ p: PeerInfo, pin: String, remember: Bool) async throws -> PeerClient {
        let c = PeerClient(peer: p, clientName: deviceName, clientId: deviceId)
        let key = try await c.login(pin: pin, remember: remember)
        if remember, let key, let fp = c.fingerprint {
            savedPeers[p.id] = SavedPeer(fingerprint: fp, deviceKey: key, name: p.name)
            Settings.savedPeers = savedPeers
        }
        clients[p.id] = c
        return c
    }

    func forgetSavedPeer(_ id: String) {
        savedPeers[id] = nil
        Settings.savedPeers = savedPeers
    }

    // MARK: folder sync

    func addSyncPair(_ p: SyncPair) {
        syncPairs.append(p)
        Settings.syncPairs = syncPairs
        Task { await syncAll(only: p.id) }
    }

    func removeSyncPair(_ id: String) {
        syncPairs.removeAll { $0.id == id }
        Settings.syncPairs = syncPairs
        try? FileManager.default.removeItem(at: SyncEngine.statePath(id))
    }

    func setSyncEnabled(_ id: String, _ on: Bool) {
        guard let i = syncPairs.firstIndex(where: { $0.id == id }) else { return }
        syncPairs[i].enabled = on
        Settings.syncPairs = syncPairs
        if on { Task { await syncAll(only: id) } }
    }

    private var syncClients: [String: PeerClient] = [:]

    /// Runs every enabled sync pair whose device is on the network (or just one).
    func syncAll(only: String? = nil) async {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false; Settings.syncPairs = syncPairs }
        for pair in syncPairs where pair.enabled && (only == nil || pair.id == only) {
            func setResult(_ r: String, synced: Bool = false) {
                guard let i = syncPairs.firstIndex(where: { $0.id == pair.id }) else { return }
                syncPairs[i].lastResult = r
                if synced { syncPairs[i].lastSync = Date() }
            }
            guard let peer = discovery.peers.first(where: { $0.id == pair.peerId }) else {
                setResult("Waiting for \(pair.peerName) to be on the network"); continue
            }
            guard savedPeers[peer.id] != nil else {
                setResult("Open \(pair.peerName) once and choose to trust this device, so it can sync without the PIN"); continue
            }
            do {
                var c = syncClients[peer.id]
                if c == nil || c!.peer.host != peer.host || c!.peer.port != peer.port {
                    c = try await connectSilently(peer)
                    syncClients[peer.id] = c
                }
                guard let client = c else { setResult("Couldn't sign in to \(pair.peerName)"); continue }
                let current = syncPairs.first { $0.id == pair.id } ?? pair
                let summary: SyncSummary
                do {
                    summary = try await SyncEngine.run(current, client: client, statePath: SyncEngine.statePath(pair.id))
                } catch let e as PeerError where e.status == 401 {
                    // The other device restarted: sign in again once.
                    guard let again = try await connectSilently(peer) else { throw e }
                    syncClients[peer.id] = again
                    summary = try await SyncEngine.run(current, client: again, statePath: SyncEngine.statePath(pair.id))
                }
                setResult(summary.description, synced: true)
            } catch {
                setResult("Failed: \(error.localizedDescription)")
            }
        }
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

    // MARK: work in progress (other devices downloading from here, imports, background time)

    /// Files arriving from another device: a Transfers row and a short banner.
    private func received(_ file: URL, from client: String) {
        let t = Transfer(name: file.lastPathComponent, isDownload: true, peerName: client, localURL: file, origin: .peerSent)
        if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { t.done = Int64(size); t.total = Int64(size) }
        t.state = .done
        transfers.insert(t, at: 0)
        recentlyAdded.insert(file.standardizedFileURL.path)
        filesVersion += 1
        #if os(iOS)
        autoSaveToPhotos(file)
        #endif
        arrivals.append(file.lastPathComponent)
        let n = arrivals.count
        arrivalNote = n == 1 ? "\(client) sent you \(arrivals[0])" : "\(client) sent you \(n) files"
        arrivalClear?.cancel()
        arrivalClear = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.arrivals = []
            self?.arrivalNote = nil
        }
    }

    func dismissArrivalNote() { arrivals = []; arrivalNote = nil }

    /// Runs every second: mirrors downloads other devices make from here into Transfers, and keeps
    /// the app awake on iPhone while anything is moving.
    private func trackWork() {
        if let server {
            let snapshot = server.outgoingSnapshot()
            for o in snapshot {
                let t: Transfer
                if let e = servedRows[o.key], !(e.state == .done && o.streams > 0 && o.sent < o.size) {
                    t = e
                } else {
                    // First sight of this download, or the same file downloaded again.
                    t = Transfer(name: o.name, isDownload: false, peerName: o.clientName, localURL: nil, origin: .peerDownloading)
                    servedRows[o.key] = t
                    transfers.insert(t, at: 0)
                }
                if t.done != o.sent { t.done = o.sent }
                if t.total != o.size { t.total = o.size }
                if o.streams > 0 {
                    if t.state != .running { t.state = .running }
                } else if t.state == .running {
                    if o.sent >= o.size { t.state = .done }
                    else if Date().timeIntervalSince(o.updated) > 20 { t.state = .cancelled }
                }
            }
            let live = Set(snapshot.map(\.key))
            servedRows = servedRows.filter { live.contains($0.key) }

            // Files other devices are sending here. When one finishes, received() adds its "done" row.
            var seen = Set<String>()
            for i in server.incomingSnapshot() where i.active {
                seen.insert(i.id)
                let t: Transfer
                if let e = incomingRows[i.id] { t = e } else {
                    t = Transfer(name: i.name, isDownload: true, peerName: i.clientName, localURL: nil, origin: .peerSent)
                    incomingRows[i.id] = t
                    transfers.insert(t, at: 0)
                }
                if t.done != i.offset { t.done = i.offset }
                if t.total != i.size { t.total = i.size }
            }
            for (id, t) in incomingRows where !seen.contains(id) {
                transfers.removeAll { $0 === t }
                incomingRows[id] = nil
            }
        }
        #if os(iOS)
        let running = transfers.filter { $0.state == .running }
        let busy = !running.isEmpty || importProgress != nil
        var title = "LocalFiles"
        if let p = importProgress { title = "Adding \(p.total) item\(p.total == 1 ? "" : "s") to share" }
        else if running.contains(where: { $0.origin == .here && !$0.isDownload }) { title = "Sending files" }
        else if running.contains(where: { $0.origin == .peerDownloading }) { title = "Sharing files" }
        else if !running.isEmpty { title = "Receiving files" }
        let names = Set(running.map(\.peerName)).sorted().joined(separator: ", ")
        let subtitle = running.isEmpty ? "" : "\(running.count) file\(running.count == 1 ? "" : "s") · \(names)"
        let done = running.reduce(Int64(0)) { $0 + max(0, $1.done) } + Int64(importProgress?.done ?? 0)
        let total = running.reduce(Int64(0)) { $0 + max($1.done, $1.total) } + Int64(importProgress?.total ?? 0)
        keeper.update(busy: busy, title: title, subtitle: subtitle, done: done, total: total)
        // Don't let the screen lock while another device is using this iPhone or files are moving.
        let wantAwake = keeper.appActive && (busy || (sharing && !connectedFrom.isEmpty))
        if UIApplication.shared.isIdleTimerDisabled != wantAwake { UIApplication.shared.isIdleTimerDisabled = wantAwake }
        #endif
    }

    /// Stops everything this device is sending or downloading (the system asked us to stop).
    func cancelRunning() {
        for t in transfers where t.state == .running && t.origin == .here { t.cancelToken.cancel() }
    }

    #if os(iOS)
    static let appGroup = "group.com.ahmadkhattak.localfiles"

    /// Moves files added with "Share › LocalFiles" (left in the App Group inbox by the share
    /// extension) into the shared folder, where other devices can see them.
    func collectShareInbox() {
        let fm = FileManager.default
        guard let inbox = fm.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup)?
            .appendingPathComponent("Inbox", isDirectory: true),
              let batches = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else { return }
        var added = 0
        for batch in batches {
            let files = (try? fm.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for f in files {
                let dest = FileServer.freeName(Settings.documentsURL, f.lastPathComponent)
                if (try? fm.moveItem(at: f, to: dest)) != nil {
                    recentlyAdded.insert(dest.standardizedFileURL.path)
                    added += 1
                }
            }
            try? fm.removeItem(at: batch)
        }
        guard added > 0 else { return }
        filesVersion += 1
        arrivalNote = "Added \(added) item\(added == 1 ? "" : "s") to your shared files"
        arrivalClear?.cancel()
        arrivalClear = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.arrivalNote = nil
        }
        requestedTab = .share
    }

    /// Temporary copies of photos and files picked for "Send to a device"; deleted once sent.
    static var outboxURL: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Outbox", isDirectory: true) }
    #endif

    // MARK: transfers

    /// Sends files to the first writable shared folder on a device that's already signed in.
    func send(_ urls: [URL], to c: PeerClient) async -> String? {
        do {
            let (roots, _) = try await c.roots()
            guard let r = roots.first(where: { !$0.readOnly }) else { return "\(c.peer.name) isn't accepting files: its shared folders are read-only." }
            let ts = await upload(c, root: r.id, dir: "", urls: urls)
            cleanOutbox(urls)
            if let f = ts.first(where: { $0.state == .failed }) { return "Sending failed: \(f.error ?? "")" }
            return nil
        } catch {
            cleanOutbox(urls)
            return error.localizedDescription
        }
    }

    /// Deletes temporary copies made for sending (photos picked on iPhone), so they don't take up space.
    func cleanOutbox(_ urls: [URL]) {
        #if os(iOS)
        let box = Self.outboxURL.standardizedFileURL.path
        for u in urls where u.standardizedFileURL.path.hasPrefix(box) {
            try? FileManager.default.removeItem(at: u.deletingLastPathComponent())
        }
        #endif
    }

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

/// The main window's sections.
enum AppTab: Hashable { case devices, share, transfers, sync }
