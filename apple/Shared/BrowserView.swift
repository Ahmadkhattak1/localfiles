import SwiftUI
import QuickLook
#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// Browses one remote device: folders, search, download, upload (incl. drag and drop).
struct BrowserView: View {
    @EnvironmentObject var model: AppModel
    let client: PeerClient

    @State private var roots: [RemoteRoot] = []
    @State private var allowUploads = false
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
    #if os(iOS)
    @State private var photos: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var preview: URL?
    #endif

    private var visible: [RemoteEntry] {
        (results ?? entries).filter { showHidden || !$0.hidden }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            if !status.isEmpty {
                Divider()
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
        .navigationTitle(client.peer.name)
        .toolbar { toolbar }
        .task { await loadRoots() }
        .dropDestination(for: URL.self) { urls, _ in
            guard allowUploads, results == nil else { return false }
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
        .photosPicker(isPresented: $showPhotos, selection: $photos, matching: .any(of: [.images, .videos]))
        .onChange(of: photos) { items in Task { await sendPhotos(items) } }
        .quickLookPreview($preview)
        #endif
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
                Button("Download") { Task { await download(ids) } }
                if results != nil, ids.count == 1, let id = ids.first, let e = visible.first(where: { $0.path == id }) {
                    Button("Show in folder") { Task { await open(e.parentPath) } }
                }
            } primaryAction: { ids in
                guard ids.count == 1, let id = ids.first, let e = visible.first(where: { $0.path == id }) else { return }
                Task { e.dir ? await open(e.path) : await download([e.path]) }
            }
            #endif
            .refreshable { await open(path) }
        }
    }

    private func row(_ e: RemoteEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: e.symbol).foregroundStyle(e.dir ? Color.yellow : Color.secondary).frame(width: 22)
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
            } label: { Image(systemName: "ellipsis.circle").foregroundStyle(.secondary) }
            #endif
        }
        .contentShape(Rectangle())
        #if os(iOS)
        .onTapGesture {
            if e.dir { Task { await open(e.path) } } else { Task { await download([e.path], preview: true) } }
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
                .disabled(!allowUploads || results != nil || root == nil)
            Menu {
                Toggle("Show hidden files", isOn: Binding(get: { showHidden }, set: { showHidden = $0; Settings.showHidden = $0 }))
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
            allowUploads = r.allowUploads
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
                + (allowUploads ? " · drop files here to send them" : " · this device doesn't accept files")
        } catch let e as PeerError where e.status == 403 {
            status = "No permission to open that folder."
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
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

    func download(_ ids: Set<String>, preview: Bool = false) async {
        await download(Array(ids), preview: preview)
    }

    func download(_ ids: [String], preview: Bool = false) async {
        guard let root else { return }
        let items = visible.filter { ids.contains($0.path) }
        guard !items.isEmpty else { return }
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
        guard allowUploads else {
            status = "\(client.peer.name) doesn't accept files. Turn it on there under sharing."
            return
        }
        let target = path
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
        var urls: [URL] = []
        status = "Preparing \(items.count) item(s)…"
        for item in items {
            if let m = try? await item.loadTransferable(type: PickedMedia.self) { urls.append(m.url) }
        }
        photos = []
        await send(urls)
        for u in urls { try? FileManager.default.removeItem(at: u.deletingLastPathComponent()) }
    }
    #endif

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
