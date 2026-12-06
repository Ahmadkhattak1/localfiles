import Foundation

/// A local folder kept in step with a folder on another device (docs/PROTOCOL.md section 9).
struct SyncPair: Codable, Identifiable, Hashable {
    var id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    var localPath: String
    var peerId: String
    var peerName: String
    var root: String
    var rootName: String
    var remotePath: String
    var enabled = true
    var lastSync: Date?
    var lastResult: String?
}

struct SyncSummary: CustomStringConvertible {
    var uploaded = 0, downloaded = 0, deleted = 0, conflicts = 0, failed = 0
    var description: String {
        var parts: [String] = []
        if uploaded > 0 { parts.append("\(uploaded) sent") }
        if downloaded > 0 { parts.append("\(downloaded) received") }
        if deleted > 0 { parts.append("\(deleted) deleted") }
        if conflicts > 0 { parts.append("\(conflicts) conflict copies") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.isEmpty ? "Up to date" : parts.joined(separator: ", ")
    }
}

enum SyncEngine {
    struct Snap: Codable, Equatable {
        var dir: Bool
        var size: Int64
        var mtime: Int64
    }

    struct StateEntry: Codable {
        var local: Snap
        var remote: Snap
    }

    static func statePath(_ pairId: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalFiles/sync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(pairId).json")
    }

    static func same(_ a: Snap, _ b: Snap) -> Bool {
        a.dir == b.dir && (a.dir || (a.size == b.size && abs(a.mtime - b.mtime) <= 2000))
    }

    static func skip(_ name: String) -> Bool {
        name.hasPrefix(".") || name.hasSuffix(".lfpart") || name.hasSuffix(".lfpart.etag") || name == "node_modules"
            || name == "desktop.ini" || name == "Thumbs.db"
    }

    static func scanLocal(_ root: URL) -> [String: Snap] {
        var map: [String: Snap] = [:]
        let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents.count
        var queue = [root.standardizedFileURL.resolvingSymlinksInPath()]
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { continue }
            for u in items where !skip(u.lastPathComponent) {
                guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
                if v.isSymbolicLink == true { continue }
                let rel = u.standardizedFileURL.pathComponents.dropFirst(base).joined(separator: "/")
                if v.isDirectory == true {
                    map[rel] = Snap(dir: true, size: 0, mtime: 0)
                    queue.append(u)
                } else if v.isRegularFile == true {
                    map[rel] = Snap(dir: false, size: Int64(v.fileSize ?? 0),
                                    mtime: Int64((v.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000))
                }
            }
        }
        return map
    }

    static func conflictName(_ name: String, device: String, when: Date) -> String {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        let dev = device.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let base = "\(stem) (conflict \(dev) \(f.string(from: when)))"
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    private enum Act { case none, upload, download, deleteLocal, deleteRemote, conflict, mkLocal, mkRemote }

    private static func parent(_ rel: String) -> String { rel.contains("/") ? String(rel[..<rel.lastIndex(of: "/")!]) : "" }
    private static func nameOf(_ rel: String) -> String { rel.contains("/") ? String(rel[rel.index(after: rel.lastIndex(of: "/")!)...]) : rel }
    private static func under(_ dir: String, _ path: String) -> Bool { path.hasPrefix(dir + "/") }

    /// Runs one sync pass. The state file holds what both sides looked like when they last matched.
    static func run(_ pair: SyncPair, client c: PeerClient, statePath: URL, log: ((String) -> Void)? = nil) async throws -> SyncSummary {
        let localRoot = URL(fileURLWithPath: pair.localPath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localRoot.path, isDirectory: &isDir), isDir.boolValue else {
            throw PeerError(status: -1, message: "Local folder \(pair.localPath) is missing")
        }
        let (manifest, truncated) = try await c.manifest(root: pair.root, path: pair.remotePath)
        if truncated { throw PeerError(status: -1, message: "That folder has too many files to sync (over 100,000)") }
        let prefix = pair.remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var remote: [String: Snap] = [:]
        for e in manifest {
            let rel: String
            if prefix.isEmpty { rel = e.path } else if e.path.hasPrefix(prefix + "/") { rel = String(e.path.dropFirst(prefix.count + 1)) } else { continue }
            if rel.split(separator: "/").contains(where: { skip(String($0)) }) { continue }
            remote[rel] = Snap(dir: e.dir, size: e.dir ? 0 : e.size, mtime: e.mtime ?? 0)
        }
        let local = scanLocal(localRoot)
        var state: [String: StateEntry] = [:]
        if let d = try? Data(contentsOf: statePath), let s = try? JSONDecoder().decode([String: StateEntry].self, from: d) { state = s }
        let first = state.isEmpty && pair.lastSync == nil

        var acts: [String: Act] = [:]
        for rel in Set(local.keys).union(remote.keys).union(state.keys) {
            let L = local[rel], R = remote[rel], S = state[rel]
            var a = Act.none
            if let L, let R {
                if same(L, R) || L.dir != R.dir { a = .none }
                else if let S {
                    let lc = !same(L, S.local), rc = !same(R, S.remote)
                    a = lc && rc ? .conflict : lc ? .upload : rc ? .download : .none
                } else { a = .conflict }
            } else if let L {
                a = (S != nil && !first && same(L, S!.local)) ? .deleteLocal : (L.dir ? .mkRemote : .upload)
            } else if let R {
                a = (S != nil && !first && same(R, S!.remote)) ? .deleteRemote : (R.dir ? .mkLocal : .download)
            }
            acts[rel] = a
        }
        // Only delete a folder if everything under it is being deleted too.
        for (rel, a) in acts where a == .deleteLocal || a == .deleteRemote {
            let isDirEntry = (a == .deleteLocal ? local[rel] : remote[rel])?.dir ?? false
            guard isDirEntry else { continue }
            if acts.contains(where: { under(rel, $0.key) && $0.value != a && (local[$0.key] != nil || remote[$0.key] != nil) }) {
                acts[rel] = a == .deleteLocal ? .mkRemote : .mkLocal
            }
        }

        var sum = SyncSummary()
        func record(_ rel: String, _ l: Snap, _ r: Snap) { state[rel] = StateEntry(local: l, remote: r) }
        func localURL(_ rel: String) -> URL { rel.split(separator: "/").reduce(localRoot) { $0.appendingPathComponent(String($1)) } }
        func localSnap(_ rel: String) -> Snap {
            let u = localURL(rel)
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            if v?.isDirectory == true { return Snap(dir: true, size: 0, mtime: 0) }
            return Snap(dir: false, size: Int64(v?.fileSize ?? 0), mtime: Int64((v?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000))
        }
        func setMTime(_ u: URL, _ ms: Int64) {
            guard ms > 0 else { return }
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(ms) / 1000)], ofItemAtPath: u.path)
        }
        func remoteRel(_ rel: String) -> String { Fmt.joinRel(prefix, rel) }
        var madeRemote = Set(remote.filter { $0.value.dir }.map(\.key))
        madeRemote.insert("")
        func ensureRemoteDir(_ rel: String) async throws {
            if madeRemote.contains(rel) { return }
            try await ensureRemoteDir(parent(rel))
            do { try await c.mkdir(root: pair.root, path: remoteRel(parent(rel)), name: nameOf(rel)) } catch let e as PeerError where e.status == 409 {}
            madeRemote.insert(rel)
        }
        func save() {
            if let d = try? JSONEncoder().encode(state) { try? d.write(to: statePath, options: .atomic) }
        }

        for (rel, a) in acts where a == .none {
            if let L = local[rel], let R = remote[rel], same(L, R) { record(rel, L, R) }
            else if local[rel] == nil && remote[rel] == nil { state[rel] = nil }
        }
        func rank(_ a: Act) -> Int { a == .mkLocal || a == .mkRemote ? 0 : (a == .deleteLocal || a == .deleteRemote ? 2 : 1) }
        func depth(_ s: String) -> Int { s.filter { $0 == "/" }.count }
        let order = acts.filter { $0.value != .none }.sorted { x, y in
            if rank(x.value) != rank(y.value) { return rank(x.value) < rank(y.value) }
            let dx = depth(x.key), dy = depth(y.key)
            if dx != dy { return rank(x.value) == 2 ? dx > dy : dx < dy }
            return x.key < y.key
        }
        for (rel, a) in order {
            if Task.isCancelled { save(); throw CancellationError() }
            do {
                switch a {
                case .none: break
                case .mkLocal:
                    try FileManager.default.createDirectory(at: localURL(rel), withIntermediateDirectories: true)
                    record(rel, Snap(dir: true, size: 0, mtime: 0), Snap(dir: true, size: 0, mtime: 0))
                case .mkRemote:
                    try await ensureRemoteDir(rel)
                    record(rel, Snap(dir: true, size: 0, mtime: 0), Snap(dir: true, size: 0, mtime: 0))
                case .upload:
                    try await ensureRemoteDir(parent(rel))
                    log?("Sending \(rel)")
                    try await c.upload(root: pair.root, dir: remoteRel(parent(rel)), file: localURL(rel), name: nameOf(rel), overwrite: true) { _, _ in }
                    let ls = localSnap(rel)
                    record(rel, ls, ls)
                    sum.uploaded += 1
                case .download:
                    log?("Receiving \(rel)")
                    try await c.download(root: pair.root, path: remoteRel(rel), to: localURL(rel)) { _, _ in }
                    setMTime(localURL(rel), remote[rel]!.mtime)
                    record(rel, localSnap(rel), remote[rel]!)
                    sum.downloaded += 1
                case .conflict:
                    let copy = Fmt.joinRel(parent(rel), conflictName(nameOf(rel), device: pair.peerName, when: Date()))
                    log?("Conflict on \(rel): keeping both")
                    try await c.download(root: pair.root, path: remoteRel(rel), to: localURL(copy)) { _, _ in }
                    setMTime(localURL(copy), remote[rel]!.mtime)
                    try await c.upload(root: pair.root, dir: remoteRel(parent(rel)), file: localURL(rel), name: nameOf(rel), overwrite: true) { _, _ in }
                    let ls = localSnap(rel)
                    record(rel, ls, ls)
                    sum.conflicts += 1
                case .deleteLocal:
                    log?("Deleting \(rel) here")
                    let u = localURL(rel)
                    #if os(macOS)
                    if (try? FileManager.default.trashItem(at: u, resultingItemURL: nil)) == nil { try? FileManager.default.removeItem(at: u) }
                    #else
                    try? FileManager.default.removeItem(at: u)
                    #endif
                    for k in state.keys where k == rel || under(rel, k) { state[k] = nil }
                    sum.deleted += 1
                case .deleteRemote:
                    log?("Deleting \(rel) on \(pair.peerName)")
                    do { try await c.delete(root: pair.root, path: remoteRel(rel)) } catch let e as PeerError where e.status == 404 {}
                    for k in state.keys where k == rel || under(rel, k) { state[k] = nil }
                    sum.deleted += 1
                }
            } catch let e as PeerError where e.status == 401 || e.status == 495 || e.status == 0 {
                save()
                throw e
            } catch is CancellationError {
                save()
                throw CancellationError()
            } catch {
                sum.failed += 1
                log?("Couldn't sync \(rel): \(error.localizedDescription)")
            }
        }
        save()
        return sum
    }
}
