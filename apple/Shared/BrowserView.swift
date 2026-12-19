import SwiftUI
import QuickLook
#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif
#if os(iOS)
import PhotosUI
#endif

/// Browses one remote device: folders, search, download, upload (incl. drag and drop).
struct BrowserView: View {
    @EnvironmentObject var model: AppModel
    let client: PeerClient

    @State private var roots: [RemoteRoot] = []
    @State private var clipboard = false
    @State private var preview: URL?
    @State private var confirmDelete: [RemoteEntry] = []
    private var writable: Bool { root.map { !$0.readOnly } ?? false }
    @State private var root: RemoteRoot?
    @State private var path = ""
    @State private var entries: [RemoteEntry] = []
    @State private var results: [RemoteEntry]?
    @State private var truncated = false
    @State private var query = ""
    @State private var loading = true
    @State private var error: String?
    @State private var selection = Set<String>()
    @State private var showHidden = Settings.showHidden
    @State private var importing = false
    @State private var newFolder = false
    @State private var newFolderName = ""
    @State private var status = ""
    @State private var dropTargeted = false
    @State private var barSince: Set<UUID>?
    @State private var barDownload = true
    @State private var barWhere = ""
    #if os(iOS)
    @State private var photos: [PhotosPickerItem] = []
    @State private var showPhotos = false
    #endif

    private var visible: [RemoteEntry] {
        (results ?? entries).filter { showHidden || !$0.hidden }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if barSince != nil { transferBar; Divider() }
            content
            if !status.isEmpty {
                Divider()
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
        .navigationTitle(client.peer.name)
        .modifier(CompactTitle(name: client.peer.name))
        .toolbar { toolbar }
        .task { await loadRoots() }
        .task(id: "\(root?.id ?? "")|\(path)") {
            // Pick up files added or removed on the other device without a manual refresh.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { return }
                await quietRefresh()
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard writable, results == nil else { return false }
            Task { await send(urls) }
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 3)
                    .background(Color.accentColor.opacity(0.1))
                    .overlay(Text("Drop to send to \(client.peer.name)").font(.title2.bold()).foregroundStyle(Color.accentColor))
                    .allowsHitTesting(false)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { r in
            if case let .success(urls) = r { Task { await send(urls) } }
        }
        .alert("New folder", isPresented: $newFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") { Task { await makeFolder() } }
            Button("Cancel", role: .cancel) {}
        }
        #if os(iOS)
        .photosPicker(isPresented: $showPhotos, selection: $photos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photos) { items in Task { await sendPhotos(items) } }
        #endif
        #if os(iOS)
        .sheet(item: Binding(get: { preview.map(PreviewItem.init) }, set: { preview = $0?.url })) { item in
            QuickLookSheet(url: item.url).ignoresSafeArea()
        }
        #else
        .quickLookPreview($preview)
        #endif
        .confirmationDialog(confirmDelete.count == 1 ? "Delete \"\(confirmDelete.first?.name ?? "")\" on \(client.peer.name)?" : "Delete \(confirmDelete.count) items on \(client.peer.name)?",
                            isPresented: Binding(get: { !confirmDelete.isEmpty }, set: { if !$0 { confirmDelete = [] } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) { let items = confirmDelete; Task { await delete(items) } }
        } message: {
            Text("It goes to that device's Trash or Recycle Bin where it has one.")
        }
    }

    // MARK: pieces

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if roots.count > 1 {
                    Picker("Folder", selection: $root) {
                        ForEach(roots) { Text($0.name).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: root) { _ in Task { await open("") } }
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(path.isEmpty ? "Search \(root?.name ?? "")" : "Search in \(path.split(separator: "/").last ?? "")", text: $query)
                        .textFieldStyle(.plain)
                        .onSubmit { Task { await search() } }
                    if results != nil {
                        Button { results = nil; query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless)
                    }
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
                #if os(macOS)
                SecureBadge(text: "Encrypted connection")
                #endif
            }
            if results == nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        Button(root?.name ?? "") { Task { await open("") } }.buttonStyle(.borderless)
                        let parts = path.split(separator: "/").map(String.init)
                        ForEach(parts.indices, id: \.self) { i in
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                            Button(parts[i]) { Task { await open(parts[0...i].joined(separator: "/")) } }.buttonStyle(.borderless)
                        }
                    }
                }
            } else {
                Text("\((results ?? []).count) results for \"\(query)\"\(truncated ? " (first results only)" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    @ViewBuilder private var content: some View {
        if loading && entries.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text(error).multilineTextAlignment(.center)
                Button("Retry") { Task { root == nil ? await loadRoots() : await open(path) } }
            }
            .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visible.isEmpty {
            Text(results != nil ? "No matches." : "This folder is empty.")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $selection) {
                ForEach(visible) { e in row(e).tag(e.path) }
            }
            #if os(macOS)
            .contextMenu(forSelectionType: String.self) { ids in
                if ids.count == 1, let id = ids.first, let e = visible.first(where: { $0.path == id }), !e.dir {
                    Button("Open") { Task { await openFile(e) } }
                }
                Button("Download") { Task { await download(ids) } }
                if writable {
                    Divider()
                    Button("Delete…", role: .destructive) { confirmDelete = visible.filter { ids.contains($0.path) } }
                }
                if results != nil, ids.count == 1, let id = ids.first, let e = visible.first(where: { $0.path == id }) {
                    Button("Show in folder") { Task { await open(e.parentPath) } }
                }
            } primaryAction: { ids in
                guard ids.count == 1, let id = ids.first, let e = visible.first(where: { $0.path == id }) else { return }
                Task { e.dir ? await open(e.path) : await openFile(e) }
            }
            #endif
            .refreshable { await open(path) }
        }
    }

    private func row(_ e: RemoteEntry) -> some View {
        HStack(spacing: 10) {
            ThumbView(client: client, root: root?.id ?? "", entry: e)
            VStack(alignment: .leading, spacing: 2) {
                Text(e.name).lineLimit(1).truncationMode(.middle)
                Text([e.dir ? "" : Fmt.bytes(e.size), Fmt.date(e.modified), results != nil ? (e.parentPath.isEmpty ? "/" : e.parentPath) : ""]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            #if os(iOS)
            Menu {
                Button(e.dir ? "Download folder" : "Download") { Task { await download([e.path]) } }
                if results != nil { Button("Show in folder") { Task { await open(e.parentPath) } } }
                if writable { Button("Delete…", role: .destructive) { confirmDelete = [e] } }
            } label: { Image(systemName: "ellipsis.circle").foregroundStyle(.secondary) }
            #endif
        }
        .contentShape(Rectangle())
        #if os(iOS)
        .onTapGesture {
            if e.dir { Task { await open(e.path) } } else { Task { await openFile(e) } }
        }
        #endif
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            #if os(macOS)
            Button { Task { await up() } } label: { Label("Up", systemImage: "arrow.up") }
                .disabled(path.isEmpty && results == nil)
            Button { Task { await download(selection) } } label: { Label("Download", systemImage: "arrow.down.circle") }
                .disabled(selection.isEmpty)
            #endif
            Menu {
                Button { importing = true } label: { Label("Send files or folders…", systemImage: "doc.badge.plus") }
                #if os(iOS)
                Button { showPhotos = true } label: { Label("Send photos & videos…", systemImage: "photo") }
                #endif
                Button { newFolderName = ""; newFolder = true } label: { Label("New folder", systemImage: "folder.badge.plus") }
            } label: { Label("Send here", systemImage: "square.and.arrow.up") }
                .disabled(!writable || results != nil)
            Menu {
                Toggle("Show hidden files", isOn: Binding(get: { showHidden }, set: { showHidden = $0; Settings.showHidden = $0 }))
                Button { Task { await syncHere() } } label: { Label("Sync this folder…", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(root == nil || results != nil)
                Section("Clipboard") {
                    Button("Copy their clipboard here") { Task { await getClipboard() } }.disabled(!clipboard)
                    Button("Send my clipboard to them") { Task { await sendClipboard() } }.disabled(!clipboard)
                }
                #if os(iOS)
                if !selection.isEmpty { Button("Download selected") { Task { await download(selection) } } }
                #endif
                #if os(macOS)
                Button("Open my Downloads folder") { NSWorkspace.shared.open(Settings.downloadsURL) }
                #endif
            } label: { Label("More", systemImage: "ellipsis.circle") }
        }
    }

    // MARK: actions

    func loadRoots() async {
        loading = true
        do {
            let r = try await client.roots()
            roots = r.roots
            clipboard = r.clipboard
            if roots.isEmpty {
                error = "\(client.peer.name) isn't sharing any folders."
                loading = false
                return
            }
            root = roots.first
            await open("")
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    func open(_ p: String) async {
        guard let root else { return }
        loading = true
        error = nil
        do {
            let list = try await client.list(root: root.id, path: p)
            entries = list.sorted { a, b in
                a.dir != b.dir ? a.dir : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            path = p
            results = nil
            query = ""
            selection = []
            status = "\(entries.filter(\.dir).count) folders, \(entries.filter { !$0.dir }.count) files"
                + (writable ? " · drop files here to send them" : " · this folder is read-only")
        } catch let e as PeerError where e.status == 403 {
            status = "No permission to open that folder."
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    /// Re-reads the open folder in the background; changes the list only if something changed.
    func quietRefresh() async {
        guard let root, results == nil, !loading, error == nil, selection.isEmpty else { return }
        let at = path
        guard let list = try? await client.list(root: root.id, path: at), at == path, results == nil, !loading else { return }
        let sorted = list.sorted { a, b in
            a.dir != b.dir ? a.dir : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        guard sorted != entries else { return }
        entries = sorted
        status = "\(entries.filter(\.dir).count) folders, \(entries.filter { !$0.dir }.count) files"
            + (writable ? " · drop files here to send them" : " · this folder is read-only")
    }

    func up() async {
        if results != nil { results = nil; return }
        let parts = path.split(separator: "/")
        await open(parts.dropLast().joined(separator: "/"))
    }

    func search() async {
        guard let root else { return }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { results = nil; return }
        status = "Searching…"
        do {
            let r = try await client.search(root: root.id, path: path, query: q)
            results = r.results
            truncated = r.truncated
            selection = []
            status = ""
        } catch {
            status = "Search failed: \(error.localizedDescription)"
        }
    }

    // MARK: transfer bar: shows right away what started, where it goes, and how far it is

    private func startBar(download: Bool, where w: String) {
        barSince = Set(model.transfers.map(\.id))
        barDownload = download
        barWhere = w
    }

    private var barItems: [Transfer] {
        guard let since = barSince else { return [] }
        return model.transfers.filter { !since.contains($0.id) && $0.peerName == client.peer.name && $0.isDownload == barDownload }
    }

    private var transferBar: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let items = barItems
            let what = items.count == 1 ? items[0].name : "\(items.count) items"
            let done = items.reduce(Int64(0)) { $0 + max(0, $1.done) }
            let total = items.reduce(Int64(0)) { $0 + max(0, $1.total) }
            let running = items.isEmpty || items.contains { $0.state == .running }
            let failed = items.first { $0.state == .failed }
            HStack(spacing: 12) {
                Image(systemName: failed != nil ? "exclamationmark.triangle.fill" : running ? (barDownload ? "arrow.down.circle.fill" : "arrow.up.circle.fill") : "checkmark.circle.fill")
                    .font(.title2).foregroundStyle(failed != nil ? Color.orange : running ? Color.accentColor : Color.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text(failed != nil ? "\(barDownload ? "Download" : "Send") failed: \(failed?.error ?? "")"
                         : running ? "\(barDownload ? "Downloading" : "Sending") \(items.isEmpty ? "…" : what)\(total > 0 ? " · \(Int(100 * done / max(total, 1)))%" : "")"
                         : "\(barDownload ? "Downloaded" : "Sent") \(what)")
                        .font(.callout.weight(.semibold)).lineLimit(1)
                    Text(running && total > 0 ? "\(barWhere) · \(Fmt.bytes(done)) of \(Fmt.bytes(total))" : barWhere)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    if running {
                        if total > 0 { ProgressView(value: Double(done), total: Double(total)) } else { ProgressView().progressViewStyle(.linear) }
                    }
                }
                Spacer()
                #if os(macOS)
                if barDownload && !running && failed == nil {
                    Button("Show in Finder") {
                        if items.count == 1, let u = items[0].localURL { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                        else { NSWorkspace.shared.open(Settings.downloadsURL) }
                    }
                }
                #endif
                Button("View in Transfers") { model.requestedTab = .transfers }.buttonStyle(.borderedProminent)
                Button { barSince = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.08))
        }
    }

    func download(_ ids: Set<String>, preview: Bool = false) async {
        await download(Array(ids), preview: preview)
    }

    func download(_ ids: [String], preview: Bool = false) async {
        guard let root else { return }
        let items = visible.filter { ids.contains($0.path) }
        guard !items.isEmpty else { return }
        #if os(iOS)
        startBar(download: true, where: "From \(client.peer.name) to Files › On My \(deviceKind) › LocalFiles › Received")
        #else
        startBar(download: true, where: "From \(client.peer.name) to your Downloads folder")
        #endif
        status = items.count == 1 ? "Downloading \(items[0].name)…" : "Downloading \(items.count) items…"
        var done: [Transfer] = []
        for e in items { done.append(await model.download(client, root: root.id, entry: e)) }
        if let f = done.first(where: { $0.state == .failed }) {
            status = "Download failed: \(f.error ?? "")"
        } else {
            status = "Saved to \(Settings.downloadsURL.path)"
            #if os(iOS)
            if preview, done.count == 1, let u = done[0].localURL, !items[0].dir { self.preview = u }
            #endif
        }
    }

    func send(_ urls: [URL]) async {
        guard let root, !urls.isEmpty else { return }
        guard writable else {
            status = "\"\(root.name)\" is read-only on \(client.peer.name)."
            return
        }
        let target = path
        startBar(download: false, where: "To \(client.peer.name) › \(root.name)\(target.isEmpty ? "" : " › " + target.replacingOccurrences(of: "/", with: " › "))")
        status = "Sending \(urls.count) item(s) to \(client.peer.name)…"
        let ts = await model.upload(client, root: root.id, dir: target, urls: urls)
        if let f = ts.first(where: { $0.state == .failed }) {
            status = "Send failed: \(f.error ?? "")"
        } else {
            status = "Sent to \(client.peer.name)"
        }
        if path == target && results == nil { await open(path) }
    }

    #if os(iOS)
    func sendPhotos(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        photos = []
        status = "Preparing \(items.count) item(s)…"
        let urls = await model.importMedia(items, share: false)
        await send(urls)
        model.cleanOutbox(urls)
    }
    #endif

    /// Downloads a copy to a temporary folder and shows it with Quick Look.
    func openFile(_ e: RemoteEntry) async {
        guard let root else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let dest = dir.appendingPathComponent(e.name)
        status = "Opening \(e.name)…"
        do {
            try await client.download(root: root.id, path: e.path, to: dest) { done, total in
                if total > 0 { Task { @MainActor in status = "Opening \(e.name)… \(Int(100 * done / max(total, 1)))%" } }
            }
            status = "Showing a copy of \(e.name). Use Download to keep it."
            preview = dest
        } catch {
            status = "Could not open \(e.name): \(error.localizedDescription)"
        }
    }

    func delete(_ items: [RemoteEntry]) async {
        guard let root else { return }
        confirmDelete = []
        do {
            for e in items { try await client.delete(root: root.id, path: e.path) }
            status = "Deleted \(items.count == 1 ? items[0].name : "\(items.count) items")"
        } catch {
            status = "Could not delete: \(error.localizedDescription)"
        }
        if results != nil { results?.removeAll { x in items.contains(x) } } else { await open(path) }
    }

    func getClipboard() async {
        do {
            let text = try await client.clipboard()
            if text.isEmpty { status = "\(client.peer.name)'s clipboard has no text."; return }
            Clip.local = text
            status = "Copied \(client.peer.name)'s clipboard here (\(text.count) characters)."
        } catch { status = error.localizedDescription }
    }

    func sendClipboard() async {
        guard let text = Clip.local, !text.isEmpty else { status = "Your clipboard has no text to send."; return }
        do {
            try await client.setClipboard(text)
            status = "Sent your clipboard to \(client.peer.name)."
        } catch { status = error.localizedDescription }
    }

    func syncHere() async {
        guard let root else { return }
        guard model.savedPeers[client.peer.id] != nil else {
            status = "To sync, \(client.peer.name) must trust this device: go back, long-press or right-click it, choose Forget trust, then open it again and keep \"Trust this device\" on."
            return
        }
        let label = path.isEmpty ? root.name : String(path.split(separator: "/").last ?? "")
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Sync"
        panel.message = "Choose the folder on this Mac to keep the same as \"\(label)\" on \(client.peer.name)"
        guard panel.runModal() == .OK, let local = panel.url else { return }
        #else
        let local = Settings.documentsURL.appendingPathComponent("Synced", isDirectory: true).appendingPathComponent(label, isDirectory: true)
        try? FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        #endif
        if model.syncPairs.contains(where: { $0.localPath == local.path }) { status = "That folder is already being synced."; return }
        model.addSyncPair(SyncPair(localPath: local.path, peerId: client.peer.id, peerName: client.peer.name,
                                   root: root.id, rootName: root.name, remotePath: path))
        status = "Syncing \"\(label)\" with \(local.path). See Sync for progress."
    }

    func makeFolder() async {
        guard let root else { return }
        let n = newFolderName.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        do {
            try await client.mkdir(root: root.id, path: path, name: n)
            await open(path)
        } catch {
            status = "Could not create the folder: \(error.localizedDescription)"
        }
    }
}


/// A small thumbnail for photos, videos and PDFs (from the other device), or the file-type icon.
struct ThumbView: View {
    let client: PeerClient
    let root: String
    let entry: RemoteEntry
    @State private var image: Image?

    static let cache = NSCache<NSString, NSData>()

    var body: some View {
        Group {
            if let image {
                image.resizable().scaledToFill().frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Image(systemName: entry.symbol).foregroundStyle(entry.dir ? Color.yellow : Color.secondary).frame(width: 32, height: 32)
            }
        }
        .task(id: entry.path) { await load() }
    }

    private func load() async {
        guard !entry.dir, client.peer.has("thumb"),
              MimeTypes.previewable.contains((entry.name as NSString).pathExtension.lowercased()) else { return }
        let key = "\(client.peer.id)|\(root)|\(entry.path)|\(entry.mtime ?? 0)" as NSString
        var data = Self.cache.object(forKey: key) as Data?
        if data == nil {
            data = await client.thumb(root: root, path: entry.path, size: 96)
            if let data { Self.cache.setObject(data as NSData, forKey: key) }
        }
        guard let data else { return }
        #if os(macOS)
        if let img = NSImage(data: data) { image = Image(nsImage: img) }
        #else
        if let img = UIImage(data: data) { image = Image(uiImage: img) }
        #endif
    }
}

/// iPhone: a compact bar with the device name and a small lock, and no tall empty title area.
struct CompactTitle: ViewModifier {
    let name: String
    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { SecureTitle(name: name) } }
        #else
        content
        #endif
    }
}

#if os(iOS)
/// The device name in the navigation bar with a small green lock. Tapping it explains the encryption.
struct SecureTitle: View {
    let name: String
    @State private var show = false
    var body: some View {
        Button { show = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.green)
                Text(name).font(.headline).foregroundStyle(.primary).lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), encrypted connection")
        .alert("Encrypted connection", isPresented: $show) {
            Button("OK", role: .cancel) {}
        } message: { Text(encryptionExplainer) }
    }
}
#endif
