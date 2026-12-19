#if os(iOS)
import BackgroundTasks
import Photos
import PhotosUI
import QuickLook
import QuickLookThumbnailing
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
            let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle.isEmpty ? "Keeps going if you lock your \(deviceKind)" : subtitle)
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
                t.updateTitle(title, subtitle: subtitle.isEmpty ? "Keeps going if you lock your \(deviceKind)" : subtitle)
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

    /// Photos and videos other devices send here also go into the Photos library (if that's on).
    func autoSaveToPhotos(_ file: URL) {
        guard Settings.saveReceivedToPhotos, PhotoSaver.isMedia(file) else { return }
        Task { _ = await PhotoSaver.save([file]) }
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

/// The way into this iPhone's shared files, at the top of the Devices screen.
struct PhoneActions: View {
    @EnvironmentObject var model: AppModel
    @State private var sharedCount = 0

    var body: some View {
        Button { model.requestedTab = .share } label: {
            HStack(spacing: 14) {
                Image(systemName: "square.and.arrow.up.on.square.fill").font(.system(size: 24, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Share files from this \(deviceKind)").font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                    Text(sharedCount == 0 ? "Add photos and files for your devices" : "\(sharedCount) shared")
                        .font(.caption).opacity(0.8).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).opacity(0.6)
            }
            .foregroundStyle(Color.accentColor)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.accentColor.opacity(0.12)))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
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
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var confirmRemove = false
    @State private var note: String?
    // Press, hold and drag across tiles to select (or unselect) a whole run, like Photos.
    @State private var frames: [String: CGRect] = [:]
    @State private var dragActive = false
    @State private var dragBase: Set<String>?
    @State private var dragAdds = true

    private var isTop: Bool { folder.standardizedFileURL.path == Settings.documentsURL.standardizedFileURL.path }
    private var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }
    private var chosen: [LocalItem] { items.filter { selection.contains($0.id) } }
    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 4)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if isTop {
                    status
                    HStack(spacing: 12) {
                        PhotosPicker(selection: $photos, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current) {
                            ActionTile(title: "Photos & videos", systemImage: "photo.on.rectangle.angled")
                        }
                        .buttonStyle(.plain)
                        Button { pickFiles = true } label: { ActionTile(title: "Files", systemImage: "folder.fill.badge.plus") }
                            .buttonStyle(.plain)
                    }
                    if let p = model.importProgress {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Adding \(p.done) of \(p.total)…").font(.callout)
                            ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                        }
                    }
                }
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
                if items.isEmpty {
                    Text(isTop ? "Nothing shared yet." : "This folder is empty.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 30)
                } else {
                    Text("\(items.count) item\(items.count == 1 ? "" : "s") · \(Fmt.bytes(totalSize))")
                        .font(.footnote).foregroundStyle(.secondary)
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(items) { item in
                            tile(item).background(GeometryReader { g in
                                Color.clear.preference(key: TileFrames.self, value: [item.id: g.frame(in: .named("grid"))])
                            })
                        }
                    }
                    .coordinateSpace(name: "grid")
                    .onPreferenceChange(TileFrames.self) { frames = $0 }
                    .simultaneousGesture(dragSelect, including: selecting ? .all : .subviews)
                }
            }
            .padding(16)
        }
        .scrollDisabled(dragActive)
        .navigationTitle(isTop ? "Shared files" : folder.lastPathComponent)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !items.isEmpty {
                    Button(selecting ? "Done" : "Select") { selecting.toggle(); selection = [] }
                }
            }
        }
        // A bar above the tab bar while selecting (a toolbar .bottomBar is hidden behind the tab bar).
        .safeAreaInset(edge: .bottom) {
            if selecting {
                HStack(spacing: 10) {
                    Button(selection.count == items.count ? "None" : "All") {
                        selection = selection.count == items.count ? [] : Set(items.map(\.id))
                    }
                    .buttonStyle(.bordered)
                    Text(selection.isEmpty ? "Tap or drag to select" : "\(selection.count) selected")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: .infinity)
                    Button { Task { await saveToPhotos(chosen.map(\.url)) } } label: { Image(systemName: "photo.badge.arrow.down") }
                        .buttonStyle(.bordered)
                        .disabled(!chosen.contains { PhotoSaver.isMedia($0.url) })
                        .accessibilityLabel("Save to Photos")
                    Button(role: .destructive) { confirmRemove = true } label: { Label("Remove", systemImage: "trash") }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .disabled(selection.isEmpty)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.bar)
            }
        }
        .confirmationDialog("Remove \(selection.count) item\(selection.count == 1 ? "" : "s") from this \(deviceKind)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                model.removeShared(chosen.map(\.url))
                selection = []
                selecting = false
            }
        } message: {
            Text("Your other devices won't see them any more. Your Photos library isn't affected.")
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
        .sheet(item: Binding(get: { preview.map(PreviewItem.init) }, set: { preview = $0?.url })) { item in
            QuickLookSheet(url: item.url).ignoresSafeArea()
        }
        .refreshable { await load() }
        .task(id: model.filesVersion) { await load() }
    }

    /// Hold a tile for a moment, then drag: every tile between the first and the one under your finger
    /// gets selected (or unselected, if the first one was already selected). Works in select mode.
    private var dragSelect: some Gesture {
        LongPressGesture(minimumDuration: 0.25)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("grid")))
            .onChanged { value in
                guard case let .second(true, drag) = value, let drag else { return }
                guard let start = id(at: drag.startLocation) else { return }
                if dragBase == nil {
                    dragBase = selection
                    dragAdds = !selection.contains(start)
                    dragActive = true
                }
                guard let now = id(at: drag.location),
                      let a = items.firstIndex(where: { $0.id == start }),
                      let b = items.firstIndex(where: { $0.id == now }) else { return }
                let run = Set(items[min(a, b)...max(a, b)].map(\.id))
                selection = dragAdds ? dragBase!.union(run) : dragBase!.subtracting(run)
            }
            .onEnded { _ in
                dragBase = nil
                dragActive = false
            }
    }

    private func id(at p: CGPoint) -> String? { frames.first { $0.value.contains(p) }?.key }

    /// Icons in one fixed-width column, so every row's text starts at the same place.
    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name).font(.body).foregroundStyle(Color.accentColor).frame(width: 24)
    }

    /// Sharing on/off and the PIN, always in view, with a clearly labelled way to the other settings.
    private var status: some View {
        VStack(spacing: 0) {
            Toggle(isOn: Binding(get: { model.sharing }, set: { $0 ? model.startSharing() : model.stopSharing() })) {
                HStack(spacing: 12) {
                    rowIcon("antenna.radiowaves.left.and.right")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Share this \(deviceKind)").font(.headline)
                    if model.sharing {
                        Text("Visible to your devices · PIN \(model.pin)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("Off: your devices can't see this \(deviceKind)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                }
            }
            .tint(.green)
            .padding(14)
            Divider().padding(.leading, 50)
            Toggle(isOn: Binding(get: { model.clipboardEnabled }, set: model.setClipboardEnabled)) {
                HStack(spacing: 12) { rowIcon("doc.on.clipboard"); Text("Share clipboard") }
            }
            .tint(.green)
            .padding(14)
            Divider().padding(.leading, 50)
            NavigationLink { ShareView() } label: {
                HStack {
                    HStack(spacing: 12) { rowIcon("gearshape"); Text("Name, PIN and trusted devices").lineLimit(1) }
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.secondary.opacity(0.1)))
    }

    @ViewBuilder private func tile(_ item: LocalItem) -> some View {
        let picked = selection.contains(item.id)
        let face = ZStack(alignment: .topTrailing) {
            GridThumb(item: item, isReceived: isTop && item.isDir && item.name == "Received")
            if model.recentlyAdded.contains(item.url.standardizedFileURL.path) && !selecting {
                Text("New").font(.caption2.weight(.bold)).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor)).foregroundStyle(.white).padding(5)
            }
            if selecting {
                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(picked ? Color.accentColor : .white)
                    .shadow(radius: 2).padding(5)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.accentColor, lineWidth: picked ? 3 : 0))
        Group {
            if item.isDir && !selecting {
                NavigationLink { SharedFilesView(folder: item.url) } label: { face }.buttonStyle(.plain)
            } else {
                Button {
                    if selecting { if picked { selection.remove(item.id) } else { selection.insert(item.id) } }
                    else { preview = item.url }
                } label: { face }
                .buttonStyle(.plain)
            }
        }
        .contextMenu {
            // While selecting, holding a tile starts a drag-select instead.
            if !selecting {
                if !item.isDir {
                    Button { preview = item.url } label: { Label("Preview", systemImage: "eye") }
                    ShareLink(item: item.url) { Label("Share…", systemImage: "square.and.arrow.up") }
                    if PhotoSaver.isMedia(item.url) {
                        Button { Task { await saveToPhotos([item.url]) } } label: { Label("Save to Photos", systemImage: "photo.badge.arrow.down") }
                    }
                }
                Button { selecting = true; selection = [item.id] } label: { Label("Select", systemImage: "checkmark.circle") }
                Button(role: .destructive) { model.removeShared([item.url]) } label: { Label("Remove", systemImage: "trash") }
            }
        }
    }

    private func saveToPhotos(_ urls: [URL]) async {
        let r = await PhotoSaver.save(urls)
        if r.denied { note = "LocalFiles can't add to Photos. Allow it in Settings › LocalFiles › Photos." }
        else { note = "Saved \(r.saved) to Photos." }
        selection = []
        selecting = false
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
                if count == 0 { continue } // an empty Received folder is just noise
            }
            out.append(LocalItem(url: u, isDir: isDir, size: size, date: v?.creationDate ?? v?.contentModificationDate ?? .distantPast, count: count))
        }
        // Newest first, folders last.
        return out.sorted { a, b in a.isDir != b.isDir ? !a.isDir : a.date > b.date }
    }
}

struct TileFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue()) { $1 } }
}

struct PreviewItem: Identifiable { let url: URL; var id: String { url.path } }

/// Quick Look in a sheet with a Done button (swipe down closes it too).
struct QuickLookSheet: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let ql = QLPreviewController()
        ql.dataSource = context.coordinator
        context.coordinator.close = { dismiss() }
        ql.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in context.coordinator.close?() })
        return UINavigationController(rootViewController: ql)
    }

    func updateUIViewController(_ nav: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        var close: (() -> Void)?
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

/// A square tile: the picture for photos and videos, an icon and name for anything else.
struct GridThumb: View {
    let item: LocalItem
    var isReceived = false
    @State private var image: UIImage?

    var body: some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: item.isDir ? "folder.fill" : "doc.fill").font(.title2).foregroundStyle(.secondary)
                        Text(isReceived ? "Received" : item.name).font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                            .foregroundStyle(.primary).padding(.horizontal, 6)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .task(id: item.url) {
                guard !item.isDir else { return }
                let req = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: 200, height: 200), scale: UIScreen.main.scale,
                                                       representationTypes: .thumbnail)
                if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { image = rep.uiImage }
            }
    }
}

/// Puts photos and videos into the Photos library (add-only permission).
enum PhotoSaver {
    static func isMedia(_ url: URL) -> Bool {
        guard let t = UTType(filenameExtension: url.pathExtension) else { return false }
        return t.conforms(to: .image) || t.conforms(to: .movie)
    }

    /// Saves the photos and videos among `urls`. `denied` is true when Photos access is off.
    static func save(_ urls: [URL]) async -> (saved: Int, denied: Bool) {
        let media = urls.filter(isMedia)
        guard !media.isEmpty else { return (0, false) }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return (0, true) }
        var saved = 0
        for u in media {
            let isVideo = UTType(filenameExtension: u.pathExtension)?.conforms(to: .movie) == true
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: isVideo ? .video : .photo, fileURL: u, options: nil)
                }
                saved += 1
            } catch {}
        }
        return (saved, false)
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
