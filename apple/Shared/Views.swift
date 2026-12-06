import SwiftUI
import QuickLook
#if os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

// MARK: - App

@main
struct LocalFilesApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup("LocalFiles") {
            RootView()
                .environmentObject(model)
                .environmentObject(model.discovery)
                .onAppear { model.start() }
                .onChange(of: phase) { p in if p == .active { model.resume() } }
        }
        #if os(macOS)
        .defaultSize(width: 900, height: 620)
        #endif
        #if os(macOS)
        WindowGroup("Device", id: "browser", for: String.self) { $peerId in
            if let id = peerId, let c = model.clients[id] {
                BrowserView(client: c).environmentObject(model)
                    .frame(minWidth: 640, minHeight: 420)
            } else {
                Text("This device is no longer connected. Open it again from the Devices list.")
                    .padding(40)
            }
        }
        .defaultSize(width: 900, height: 620)
        #endif
    }
}

enum Tab: Hashable { case devices, share, transfers }

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var tab: Tab? = .devices
    @State private var path: [String] = []
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    func open(_ peerId: String) {
        #if os(macOS)
        openWindow(id: "browser", value: peerId)
        #else
        path.append(peerId)
        #endif
    }

    var body: some View {
        #if os(macOS)
        NavigationSplitView {
            List(selection: $tab) {
                Label("Devices", systemImage: "laptopcomputer.and.iphone").tag(Tab.devices)
                Label {
                    HStack {
                        Text("Share this Mac")
                        if model.sharing { Circle().fill(.green).frame(width: 7, height: 7) }
                    }
                } icon: { Image(systemName: "dot.radiowaves.left.and.right") }.tag(Tab.share)
                Label("Transfers", systemImage: "arrow.up.arrow.down")
                    .badge(model.activeTransfers).tag(Tab.transfers)
            }
            .navigationSplitViewColumnWidth(200)
        } detail: {
            switch tab ?? .devices {
            case .devices: DevicesView(onOpen: open)
            case .share: ShareView()
            case .transfers: TransfersView()
            }
        }
        #else
        TabView {
            NavigationStack(path: $path) {
                DevicesView(onOpen: open)
                    .navigationDestination(for: String.self) { id in
                        if let c = model.clients[id] { BrowserView(client: c) } else { Text("Not connected") }
                    }
            }
            .tabItem { Label("Devices", systemImage: "laptopcomputer.and.iphone") }
            NavigationStack { ShareView() }
                .tabItem { Label("Share", systemImage: "dot.radiowaves.left.and.right") }
            NavigationStack { TransfersView() }
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                .badge(model.activeTransfers)
        }
        #endif
    }
}

// MARK: - Devices

struct DevicesView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var discovery: Discovery
    let onOpen: (String) -> Void
    @State private var pinFor: PeerInfo?
    @State private var pinError: String?
    @State private var askAddress = false
    @State private var address = ""
    @State private var alert: String?
    @State private var connecting: String?

    var body: some View {
        List {
            if let e = discovery.lastError {
                Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if discovery.scanning { ProgressView("Scanning the network…") }
            if discovery.peers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "wifi").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("Looking for devices…").font(.headline)
                    Text("Open LocalFiles on your other devices and turn on sharing. They need to be on the same Wi-Fi or network.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    HStack {
                        Button("Add by IP…") { askAddress = true }
                        Button("Scan network") { Task { await scan() } }.disabled(discovery.scanning)
                    }.buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 40)
                #if os(iOS)
                .listRowBackground(Color.clear)
                #endif
            }
            ForEach(discovery.peers) { p in
                Button { Task { await connect(p) } } label: {
                    HStack(spacing: 14) {
                        Image(systemName: p.symbol).font(.title2).frame(width: 40, height: 40)
                            .background(Circle().fill(Color.accentColor.opacity(0.15)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(.headline)
                            Text("\(p.platformLabel) · \(p.address)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if connecting == p.id { ProgressView().controlSize(.small) } else { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if p.manual { Button("Forget", role: .destructive) { model.forgetManualPeer(p) } }
                }
            }
        }
        .navigationTitle("Devices")
        .toolbar {
            ToolbarItemGroup {
                Button { discovery.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Menu {
                    Button("Add by IP address…") { askAddress = true }
                    Button("Scan network") { Task { await scan() } }
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
        .refreshable { discovery.refresh() }
        .alert("Add device by IP address", isPresented: $askAddress) {
            TextField("192.168.1.20", text: $address)
            Button("Add") { Task { await addAddress() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter the address shown on the other device under sharing.")
        }
        .alert(alert ?? "", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .sheet(item: $pinFor) { p in
            PinSheet(peer: p, error: pinError) { pin, remember in
                pinFor = nil
                Task { await login(p, pin: pin, remember: remember) }
            }
        }
    }

    func scan() async {
        let n = await discovery.scanSubnet()
        if n == 0 { alert = "The scan didn't find any devices. Make sure sharing is turned on on the other device." }
    }

    func addAddress() async {
        let a = address
        address = ""
        if await model.addManualPeer(a) == nil {
            alert = "No LocalFiles device answered at \(a). Is sharing turned on there?"
        }
    }

    func connect(_ p: PeerInfo) async {
        pinError = nil
        if let saved = Settings.savedPins[p.id] {
            connecting = p.id
            defer { connecting = nil }
            let c = PeerClient(peer: p, clientName: model.deviceName)
            do {
                try await c.login(pin: saved)
                model.clients[p.id] = c
                onOpen(p.id)
                return
            } catch let e as PeerError where e.status == 401 {
                Settings.savedPins[p.id] = nil
                pinError = "The saved PIN no longer works."
            } catch {
                pinError = "Could not reach \(p.name): \(error.localizedDescription)"
            }
        }
        pinFor = p
    }

    func login(_ p: PeerInfo, pin: String, remember: Bool) async {
        connecting = p.id
        defer { connecting = nil }
        let c = PeerClient(peer: p, clientName: model.deviceName)
        do {
            try await c.login(pin: pin)
            if remember { Settings.savedPins[p.id] = pin }
            model.clients[p.id] = c
            onOpen(p.id)
        } catch {
            pinError = error.localizedDescription
            pinFor = p
        }
    }
}

struct PinSheet: View {
    let peer: PeerInfo
    let error: String?
    let done: (String, Bool) -> Void
    @State private var pin = ""
    @State private var remember = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to \(peer.name)").font(.title3.bold())
            Text("Enter the PIN shown on that device under sharing.").foregroundStyle(.secondary)
            SecureField("PIN", text: $pin)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if !pin.isEmpty { done(pin, remember) } }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Toggle("Remember on this device", isOn: $remember)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Connect") { done(pin, remember) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(pin.isEmpty)
            }
        }
        .padding(24)
        .frame(minWidth: 340)
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
    }
}

// MARK: - Share this device

struct ShareView: View {
    @EnvironmentObject var model: AppModel
    @State private var name = ""
    @State private var newPin = ""
    @State private var editingPin = false
    @State private var importing = false
    #if os(iOS)
    @State private var photos: [PhotosPickerItem] = []
    #endif
    @State private var note: String?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { model.sharing },
                                     set: { $0 ? model.startSharing() : model.stopSharing() })) {
                    VStack(alignment: .leading) {
                        Text(model.sharing ? "Sharing is on" : "Sharing is off").font(.headline)
                        Text(model.sharing
                             ? "Devices on this network can see \"\(model.deviceName)\" and open it with the PIN."
                             : "Turn on to let your other devices browse and send files to this one.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let e = model.serverError { Text(e).foregroundStyle(.red).font(.callout) }
            }
            Section("This device") {
                HStack {
                    TextField("Device name", text: $name).onSubmit { model.setDeviceName(name) }
                    Button("Save") { model.setDeviceName(name) }.disabled(name == model.deviceName)
                }
                HStack {
                    Text("PIN")
                    Spacer()
                    Text(model.pin).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                    Button("Change") { newPin = model.pin; editingPin = true }
                }
                if model.sharing {
                    VStack(alignment: .leading) {
                        Text("Address").font(.caption).foregroundStyle(.secondary)
                        ForEach(model.addresses, id: \.self) { a in
                            Text("\(a):\(String(model.port))").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
                Toggle("Let other devices send files here", isOn: Binding(get: { model.allowUploads }, set: model.setAllowUploads))
            }
            Section {
                ForEach(model.sharedFolders, id: \.self) { f in
                    Label(f, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                    #if os(macOS)
                        .contextMenu {
                            Button("Stop sharing this folder") { model.setSharedFolders(model.sharedFolders.filter { $0 != f }) }
                        }
                    #endif
                }
                #if os(macOS)
                HStack {
                    Button("Add folder…") { pickFolder() }
                    if model.sharedFolders.count > 0 {
                        Text("Right-click a folder to stop sharing it.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                #else
                PhotosPicker(selection: $photos, matching: .any(of: [.images, .videos])) {
                    Label("Add photos and videos", systemImage: "photo.on.rectangle")
                }
                .onChange(of: photos) { items in Task { await importPhotos(items) } }
                Button { importing = true } label: { Label("Add files", systemImage: "doc.badge.plus") }
                #endif
            } header: {
                Text("Shared folders")
            } footer: {
                #if os(macOS)
                Text("Other devices can browse everything inside these folders.")
                #else
                Text("iPhone apps can only share their own folder. Add files here, or put them in Files › On My iPhone › LocalFiles. Keep the app open while other devices use it.")
                #endif
            }
            if let note { Section { Text(note).font(.callout) } }
            Section("Connected devices") {
                if model.connectedClients.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                ForEach(model.connectedClients, id: \.self) { Text($0) }
            }
            if !model.activity.isEmpty {
                Section("Recent activity") {
                    ForEach(Array(model.activity.prefix(30).enumerated()), id: \.offset) { Text($0.element).font(.callout) }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Share this device")
        .onAppear { name = model.deviceName }
        .alert("New PIN", isPresented: $editingPin) {
            TextField("At least 4 characters", text: $newPin)
            Button("Save") { if newPin.count >= 4 { model.setPin(newPin) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Devices that were connected will need the new PIN.")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { r in
            if case let .success(urls) = r { importFiles(urls) }
        }
    }

    #if os(macOS)
    func pickFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Share"
        if p.runModal() == .OK {
            var list = model.sharedFolders
            for u in p.urls where !list.contains(u.path) { list.append(u.path) }
            model.setSharedFolders(list)
        }
    }
    #endif

    func importFiles(_ urls: [URL]) {
        let dest = Settings.documentsURL
        var n = 0
        for u in urls {
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            if (try? FileManager.default.copyItem(at: u, to: FileServer.freeName(dest, u.lastPathComponent))) != nil { n += 1 }
        }
        note = "Added \(n) file(s). Other devices can now see them."
    }

    #if os(iOS)
    func importPhotos(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        var n = 0
        for item in items {
            if let f = try? await item.loadTransferable(type: PickedMedia.self) {
                let dest = FileServer.freeName(Settings.documentsURL, f.url.lastPathComponent)
                if (try? FileManager.default.moveItem(at: f.url, to: dest)) != nil { n += 1 }
            }
        }
        photos = []
        note = "Added \(n) photo(s) or video(s). Other devices can now see them."
    }
    #endif
}

#if os(iOS)
/// A photo or video exported from the Photos library as a file.
struct PickedMedia: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in copy(received.file) }
        FileRepresentation(importedContentType: .image) { received in copy(received.file) }
    }
    static func copy(_ src: URL) -> PickedMedia {
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        let f = dst.appendingPathComponent(src.lastPathComponent)
        try? FileManager.default.copyItem(at: src, to: f)
        return PickedMedia(url: f)
    }
}
#endif

// MARK: - Transfers

struct TransfersView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List {
            if model.transfers.isEmpty {
                Text("Nothing transferred yet.").foregroundStyle(.secondary)
            }
            ForEach(model.transfers) { TransferRow(t: $0) }
        }
        .navigationTitle("Transfers")
        .toolbar {
            ToolbarItemGroup {
                #if os(macOS)
                Button { NSWorkspace.shared.open(Settings.downloadsURL) } label: { Label("Downloads", systemImage: "folder") }
                #endif
                Button("Clear finished") { model.clearFinished() }
            }
        }
    }
}

struct TransferRow: View {
    @ObservedObject var t: Transfer
    @State private var preview: URL?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: t.isDownload ? "arrow.down.circle" : "arrow.up.circle")
                .font(.title2).foregroundStyle(t.state == .failed ? Color.red : Color.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                Text(t.title).lineLimit(1).truncationMode(.middle)
                if t.state == .running {
                    if let f = t.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                }
                Text(t.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if t.state == .running {
                Button { t.cancelToken.cancel() } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless)
            } else if t.state == .done, t.isDownload, let u = t.localURL {
                #if os(macOS)
                Button("Open") { NSWorkspace.shared.open(u) }
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                #else
                Button("Open") { preview = u }.buttonStyle(.borderless)
                ShareLink(item: u) { Image(systemName: "square.and.arrow.up") }.buttonStyle(.borderless)
                #endif
            }
        }
        .padding(.vertical, 4)
        .quickLookPreview($preview)
    }
}
