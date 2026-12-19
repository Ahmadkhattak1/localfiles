#if os(iOS)
import BackgroundTasks
import PhotosUI
import QuickLook
import QuickLookThumbnailing
import SwiftUI
import UIKit

// MARK: - Keep going with the screen off

/// Keeps LocalFiles running while files move and the iPhone is locked or another app is open.
///
/// iOS suspends apps soon after they leave the screen, which stops transfers and this phone's server.
/// While work is going on we hold a background task, and on iOS 26 also a continued-processing task,
/// which the system shows with a progress bar on the Lock Screen and lets run until the work is done.
@MainActor
final class BackgroundKeeper {
    private(set) var appActive = true
    /// Called when the system or the person stops the background work.
    var onExpire: (() -> Void)?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var continued: AnyObject?
    private var submitted = false
    private var busy = false
    private var idleTicks = 0
    private var lastTitle = ""
    private var observers: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.appActive = true }
        })
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.appActive = false }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.appActive = false
                if self.busy { self.beginBackgroundTime() }
            }
        })
    }

    /// Called every second with what is going on. `done` and `total` are in bytes (or items while importing).
    func update(busy now: Bool, title: String, subtitle: String, done: Int64, total: Int64) {
        if now {
            idleTicks = 0
            if !busy {
                busy = true
                beginBackgroundTime()
                startContinued(title: title, subtitle: subtitle)
            }
            report(title: title, subtitle: subtitle, done: done, total: total)
        } else if busy {
            // Wait a moment: one file finishing and the next starting shouldn't end the background time.
            idleTicks += 1
            if idleTicks >= 3 { finish() }
        }
    }

    private func beginBackgroundTime() {
        guard bgTask == .invalid else { return }
        var id = UIBackgroundTaskIdentifier.invalid
        id = UIApplication.shared.beginBackgroundTask(withName: "LocalFiles transfers") { [weak self] in
            let ended = id
            UIApplication.shared.endBackgroundTask(ended)
            Task { @MainActor in if self?.bgTask == ended { self?.bgTask = .invalid } }
        }
        bgTask = id
    }

    private func finish() {
        busy = false
        idleTicks = 0
        endContinued(success: true)
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    private func startContinued(title: String, subtitle: String) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            guard appActive, continued == nil, !submitted else { return }
            let base = Bundle.main.bundleIdentifier ?? "com.ahmadkhattak.localfiles"
            let id = "\(base).work.\(UUID().uuidString)"
            // Each request needs its own handler, registered just before it's submitted.
            let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
                guard let task = task as? BGContinuedProcessingTask else { task.setTaskCompleted(success: false); return }
                task.expirationHandler = { [weak self] in
                    Task { @MainActor in self?.continuedExpired() }
                }
                Task { @MainActor in self?.attach(task) }
            }
            guard ok else { return }
            let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle.isEmpty ? "Keeps going if you lock your iPhone" : subtitle)
            request.strategy = .fail
            do {
                try BGTaskScheduler.shared.submit(request)
                submitted = true
                lastTitle = title
            } catch {}
        }
        #endif
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        submitted = false
        guard busy else { task.setTaskCompleted(success: true); return }
        continued = task
    }
    #endif

    private func continuedExpired() {
        endContinued(success: false)
        onExpire?()
    }

    private func endContinued(success: Bool) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let t = continued as? BGContinuedProcessingTask {
            t.setTaskCompleted(success: success)
        }
        #endif
        continued = nil
    }

    private func report(title: String, subtitle: String, done: Int64, total: Int64) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let t = continued as? BGContinuedProcessingTask {
            let tot = max(total, 1)
            t.progress.totalUnitCount = tot
            t.progress.completedUnitCount = min(max(done, 0), tot)
            if title != lastTitle || !subtitle.isEmpty {
                t.updateTitle(title, subtitle: subtitle.isEmpty ? "Keeps going if you lock your iPhone" : subtitle)
                lastTitle = title
            }
        }
        #endif
    }
}

// MARK: - Adding photos and files

extension AppModel {
    /// Copies picked photos and videos, a few at a time. With `share` they go into the shared folder
    /// (and appear on other devices one by one as they land); otherwise into a temporary outbox for sending.
    func importMedia(_ items: [PhotosPickerItem], share: Bool) async -> [URL] {
        guard !items.isEmpty else { return [] }
        importProgress = (0, items.count)
        defer { importProgress = nil }
        var out: [URL] = []
        var done = 0
        await withTaskGroup(of: URL?.self) { group in
            // Three at a time: fast, without flooding memory with video exports.
            var next = 0
            while next < min(3, items.count) {
                let item = items[next]
                next += 1
                group.addTask { (try? await item.loadTransferable(type: PickedMedia.self))?.url }
            }
            for await picked in group {
                done += 1
                if let picked, let placed = place(picked, share: share) { out.append(placed) }
                importProgress = (done, items.count)
                if next < items.count {
                    let item = items[next]
                    next += 1
                    group.addTask { (try? await item.loadTransferable(type: PickedMedia.self))?.url }
                }
            }
        }
        return out
    }

    /// Copies files picked in the Files app (they may live in iCloud or another app).
    func importFiles(_ urls: [URL], share: Bool) async -> [URL] {
        guard !urls.isEmpty else { return [] }
        importProgress = (0, urls.count)
        defer { importProgress = nil }
        var out: [URL] = []
        for (i, u) in urls.enumerated() {
            let staged: URL? = await Task.detached(priority: .userInitiated) {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let f = dir.appendingPathComponent(u.lastPathComponent)
                return (try? FileManager.default.copyItem(at: u, to: f)) != nil ? f : nil
            }.value
            if let staged, let placed = place(staged, share: share) { out.append(placed) }
            importProgress = (i + 1, urls.count)
        }
        return out
    }

    /// Moves a staged file (alone in its own temporary folder) to where it belongs.
    private func place(_ staged: URL, share: Bool) -> URL? {
        let fm = FileManager.default
        let tempDir = staged.deletingLastPathComponent()
        if share {
            let dest = FileServer.freeName(Settings.documentsURL, staged.lastPathComponent)
            defer { try? fm.removeItem(at: tempDir) }
            guard (try? fm.moveItem(at: staged, to: dest)) != nil else { return nil }
            recentlyAdded.insert(dest.standardizedFileURL.path)
            filesVersion += 1
            return dest
        }
        // Sending: keep each file in its own folder in the outbox so it can be removed once sent.
        let dir = Self.outboxURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(staged.lastPathComponent)
        defer { try? fm.removeItem(at: tempDir) }
        return (try? fm.moveItem(at: staged, to: dest)) != nil ? dest : nil
    }

    /// Deletes files from this iPhone's shared folder.
    func removeShared(_ urls: [URL]) {
        for u in urls { try? FileManager.default.removeItem(at: u) }
        filesVersion += 1
    }
}

// MARK: - Big buttons

/// A large tappable tile: an icon over a short label. Text never squeezes the shape.
struct ActionTile: View {
    let title: String
    let systemImage: String
    var tint: Color = .accentColor

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage).font(.system(size: 26, weight: .semibold))
            Text(title).font(.subheadline.weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, minHeight: 88)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(tint.opacity(0.12)))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// "Send to a device" and "Share from this iPhone" at the top of the Devices screen.
struct PhoneActions: View {
    @EnvironmentObject var model: AppModel
    @State private var pickPhotos = false
    @State private var pickFiles = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var sharedCount = 0
    @State private var askKind = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { askKind = true } label: {
                    ActionTile(title: "Send to a device", systemImage: "paperplane.fill")
                }
                .buttonStyle(.plain)
                Button { model.requestedTab = .share } label: {
                    ActionTile(title: sharedCount > 0 ? "Shared files (\(sharedCount))" : "Share files", systemImage: "square.and.arrow.up.on.square.fill", tint: .green)
                }
                .buttonStyle(.plain)
            }
            if let p = model.importProgress {
                HStack(spacing: 10) {
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                    Text("Preparing \(p.done)/\(p.total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
            }
        }
        .confirmationDialog("What do you want to send?", isPresented: $askKind, titleVisibility: .visible) {
            Button("Photos and videos") { pickPhotos = true }
            Button("Files") { pickFiles = true }
        } message: {
            Text("Next you pick the device. Sending keeps going if you lock your iPhone.")
        }
        .photosPicker(isPresented: $pickPhotos, selection: $photos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .fileImporter(isPresented: $pickFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
            guard case let .success(urls) = r else { return }
            Task {
                let staged = await model.importFiles(urls, share: false)
                if !staged.isEmpty { model.pendingSend = staged }
            }
        }
        .onChange(of: photos) { items in
            guard !items.isEmpty else { return }
            photos = []
            Task {
                let staged = await model.importMedia(items, share: false)
                if !staged.isEmpty { model.pendingSend = staged }
            }
        }
        .onAppear(perform: count)
        .onChange(of: model.filesVersion) { _ in count() }
    }

    private func count() {
        let items = (try? FileManager.default.contentsOfDirectory(at: Settings.documentsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        sharedCount = items.filter { $0.lastPathComponent != "Received" }.count
    }
}

// MARK: - Files shared from this iPhone

struct LocalItem: Identifiable, Hashable {
    let url: URL
    let isDir: Bool
    let size: Int64
    let date: Date
    let count: Int
    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

/// What other devices see when they open this iPhone: add photos and files, see them, remove them.
struct SharedFilesView: View {
    @EnvironmentObject var model: AppModel
    var folder: URL = Settings.documentsURL
    @State private var items: [LocalItem] = []
    @State private var photos: [PhotosPickerItem] = []
    @State private var pickFiles = false
    @State private var preview: URL?
    @State private var selection = Set<String>()
    @State private var editMode: EditMode = .inactive
    @State private var confirmRemoveAll = false
    @State private var confirmRemoveSelected = false

    private var isTop: Bool { folder.standardizedFileURL.path == Settings.documentsURL.standardizedFileURL.path }
    private var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }

    var body: some View {
        List(selection: $selection) {
            if isTop {
                Section { status }
                Section {
                    HStack(spacing: 12) {
                        PhotosPicker(selection: $photos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current) {
                            ActionTile(title: "Photos & videos", systemImage: "photo.on.rectangle.angled")
                        }
                        .buttonStyle(.plain)
                        Button { pickFiles = true } label: { ActionTile(title: "Files", systemImage: "folder.fill.badge.plus") }
                            .buttonStyle(.plain)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    .listRowBackground(Color.clear)
                    if let p = model.importProgress {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Adding \(p.done) of \(p.total)…").font(.callout)
                            ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                        }
                    }
                } footer: {
                    Text("Added files show up on your other devices straight away. They're copies, so removing them here doesn't touch your Photos library.")
                }
            }
            Section {
                if items.isEmpty {
                    Text(isTop ? "Nothing shared yet. Add photos or files above." : "This folder is empty.")
                        .foregroundStyle(.secondary)
                }
                ForEach(items) { item in row(item).tag(item.id) }
                    .onDelete { idx in model.removeShared(idx.map { items[$0].url }) }
            } header: {
                if !items.isEmpty {
                    Text("\(isTop ? "Shared files" : folder.lastPathComponent) · \(items.count) item\(items.count == 1 ? "" : "s") · \(Fmt.bytes(totalSize))")
                }
            }
        }
        .environment(\.editMode, $editMode)
        .navigationTitle(isTop ? "Share files" : folder.lastPathComponent)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !items.isEmpty {
                    Button(editMode.isEditing ? "Done" : "Select") {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active; selection = [] }
                    }
                }
                if isTop {
                    Menu {
                        NavigationLink { ShareView() } label: { Label("Sharing settings", systemImage: "gearshape") }
                        if !items.isEmpty {
                            Button(role: .destructive) { confirmRemoveAll = true } label: { Label("Remove all files", systemImage: "trash") }
                        }
                    } label: { Label("More", systemImage: "ellipsis.circle") }
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                if editMode.isEditing {
                    Button("Select all") { selection = Set(items.map(\.id)) }
                    Spacer()
                    Button(role: .destructive) { confirmRemoveSelected = true } label: {
                        Text(selection.isEmpty ? "Remove" : "Remove \(selection.count)")
                    }
                    .disabled(selection.isEmpty)
                }
            }
        }
        .confirmationDialog("Remove all \(items.count) shared items from this iPhone?", isPresented: $confirmRemoveAll, titleVisibility: .visible) {
            Button("Remove all", role: .destructive) { model.removeShared(items.map(\.url)) }
        } message: {
            Text("This frees \(Fmt.bytes(totalSize)). Your other devices won't see these files any more. Photos in your library are not affected.")
        }
        .confirmationDialog("Remove \(selection.count) item\(selection.count == 1 ? "" : "s")?", isPresented: $confirmRemoveSelected, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                model.removeShared(items.filter { selection.contains($0.id) }.map(\.url))
                selection = []
                editMode = .inactive
            }
        }
        .fileImporter(isPresented: $pickFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
            guard case let .success(urls) = r else { return }
            Task { _ = await model.importFiles(urls, share: true) }
        }
        .onChange(of: photos) { picked in
            guard !picked.isEmpty else { return }
            photos = []
            Task { _ = await model.importMedia(picked, share: true) }
        }
        .quickLookPreview($preview)
        .refreshable { await load() }
        .task(id: model.filesVersion) { await load() }
    }

    @ViewBuilder private var status: some View {
        if model.sharing {
            VStack(alignment: .leading, spacing: 6) {
                Label("Your devices can see these files", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green)
                Text("This iPhone appears as \"\(model.deviceName)\" · PIN \(model.pin)")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("Keep LocalFiles open while another device starts downloading. Once files are moving they keep going if you lock your iPhone.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Label("Sharing is off", systemImage: "exclamationmark.circle.fill").font(.headline).foregroundStyle(.orange)
                Text("Turn it on so your other devices can see and download these files.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Turn on sharing") { model.startSharing() }.buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder private func row(_ item: LocalItem) -> some View {
        let label = HStack(spacing: 12) {
            Thumb(url: item.url, isDir: item.isDir)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.isDir && item.name == "Received" && isTop ? "Received from your devices" : item.name)
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(item.isDir ? "\(item.count) item\(item.count == 1 ? "" : "s") · \(Fmt.bytes(item.size))" : Fmt.bytes(item.size))
                    if model.recentlyAdded.contains(item.url.standardizedFileURL.path) {
                        Text("New").font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.18))).foregroundStyle(Color.accentColor)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        Group {
            if item.isDir {
                NavigationLink { SharedFilesView(folder: item.url) } label: { label }
            } else {
                Button { if !editMode.isEditing { preview = item.url } } label: { label.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
            }
        }
        .contextMenu {
            if !item.isDir {
                Button { preview = item.url } label: { Label("Preview", systemImage: "eye") }
                ShareLink(item: item.url) { Label("Share…", systemImage: "square.and.arrow.up") }
            }
            Button(role: .destructive) { model.removeShared([item.url]) } label: { Label("Remove from this iPhone", systemImage: "trash") }
        }
    }

    private func load() async {
        let dir = folder
        items = await Task.detached(priority: .userInitiated) { Self.scan(dir) }.value
        selection = selection.filter { id in items.contains { $0.id == id } }
    }

    nonisolated private static func scan(_ dir: URL) -> [LocalItem] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        var out: [LocalItem] = []
        for u in urls {
            let v = try? u.resourceValues(forKeys: Set(keys))
            let isDir = v?.isDirectory ?? false
            var size = Int64(v?.fileSize ?? 0)
            var count = 0
            if isDir {
                count = (try? fm.contentsOfDirectory(atPath: u.path).filter { !$0.hasPrefix(".") }.count) ?? 0
                size = 0
                let en = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
                while let f = en?.nextObject() as? URL { size += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            }
            out.append(LocalItem(url: u, isDir: isDir, size: size, date: v?.creationDate ?? v?.contentModificationDate ?? .distantPast, count: count))
        }
        // Folders last, newest files first.
        return out.sorted { a, b in a.isDir != b.isDir ? !a.isDir : a.date > b.date }
    }
}

/// A small square preview of a local file.
struct Thumb: View {
    let url: URL
    let isDir: Bool
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.12))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: isDir ? "folder.fill" : "doc").foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: url) {
            guard !isDir else { return }
            let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 88, height: 88), scale: 1, representationTypes: .thumbnail)
            if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { image = rep.uiImage }
        }
    }
}

/// A banner at the top of the screen when another device sends files here.
struct ArrivalBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let note = model.arrivalNote {
            HStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down.fill").foregroundStyle(.green)
                Text(note).font(.callout.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 4)
                Button("View") { model.dismissArrivalNote(); model.requestedTab = .transfers }.font(.callout)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .padding(.horizontal, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
            .onTapGesture { model.dismissArrivalNote() }
        }
    }
}
#endif
