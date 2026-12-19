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

#if os(macOS)
/// Finder › right-click › Services (or Quick Actions) › "Send with LocalFiles".
final class ServicesProvider: NSObject {
    static var deliver: (([URL]) -> Void)?
    static var deliverSync: ((URL) -> Void)?

    @objc func syncFolder(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard let folder = urls.first(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        Self.deliverSync?(folder)
    }

    @objc func sendFiles(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        Self.deliver?(urls)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let services = ServicesProvider()
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        ServicesProvider.deliver?(urls.filter(\.isFileURL))
    }
}
#endif

@main
struct LocalFilesApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif

    var body: some Scene {
        WindowGroup("LocalFiles") {
            RootView()
                .environmentObject(model)
                .environmentObject(model.discovery)
                .onAppear {
                    model.start()
                    #if os(macOS)
                    ServicesProvider.deliver = { urls in Task { @MainActor in model.pendingSend = urls } }
                    ServicesProvider.deliverSync = { url in Task { @MainActor in model.pendingSyncFolder = url } }
                    #endif
                }
                .onChange(of: phase) { p in if p == .active { model.resume() } }
                .onOpenURL { url in
                    #if os(iOS)
                    // The share extension saved files for us: put them on the network.
                    if url.scheme == "localfiles" { model.collectShareInbox(); return }
                    #endif
                    // Files shared to LocalFiles from another app ("Open in" / share sheet).
                    guard url.isFileURL else { return }
                    #if os(iOS)
                    // On iPhone they join the shared files, like a shared drive.
                    model.requestedTab = .share
                    Task { _ = await model.importFiles([url], share: true) }
                    #else
                    model.pendingSend = [url]
                    #endif
                }
                .sheet(isPresented: Binding(get: { !model.pendingSend.isEmpty }, set: { if !$0 { model.cleanOutbox(model.pendingSend); model.pendingSend = [] } })) {
                    SendPicker(urls: model.pendingSend).environmentObject(model).environmentObject(model.discovery)
                }
                .sheet(isPresented: Binding(get: { model.pendingSyncFolder != nil }, set: { if !$0 { model.pendingSyncFolder = nil } })) {
                    if let f = model.pendingSyncFolder {
                        SendPicker(urls: [f], syncMode: true).environmentObject(model).environmentObject(model.discovery)
                    }
                }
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



struct RootView: View {
    @EnvironmentObject var model: AppModel
    @State private var tab: AppTab? = .devices
    @State private var iosTab: AppTab = .devices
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
                Label("Devices", systemImage: "laptopcomputer.and.iphone").tag(AppTab.devices)
                Label {
                    HStack {
                        Text("Share this Mac")
                        if model.sharing { Circle().fill(.green).frame(width: 7, height: 7) }
                    }
                } icon: { Image(systemName: "dot.radiowaves.left.and.right") }.tag(AppTab.share)
                Label("Transfers", systemImage: "arrow.up.arrow.down")
                    .badge(model.activeTransfers).tag(AppTab.transfers)
                Label("Sync", systemImage: "arrow.triangle.2.circlepath").tag(AppTab.sync)
            }
            .navigationSplitViewColumnWidth(200)
            .onChange(of: model.requestedTab) { t in
                guard let t else { return }
                tab = t
                model.requestedTab = nil
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first { $0.identifier?.rawValue.contains("browser") != true && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            }
        } detail: {
            switch tab ?? .devices {
            case .devices: DevicesView(onOpen: open)
            case .share: ShareView()
            case .transfers: TransfersView()
            case .sync: SyncView()
            }
        }
        #else
        TabView(selection: $iosTab) {
            NavigationStack(path: $path) {
                DevicesView(onOpen: open)
                    .navigationDestination(for: String.self) { id in
                        if let c = model.clients[id] { BrowserView(client: c) } else { Text("Not connected") }
                    }
            }
            .tabItem { Label("Devices", systemImage: "laptopcomputer.and.iphone") }.tag(AppTab.devices)
            NavigationStack { SharedFilesView() }
                .tabItem { Label("Share", systemImage: "square.and.arrow.up.on.square") }.tag(AppTab.share)
            NavigationStack { TransfersView() }
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                .badge(model.activeTransfers).tag(AppTab.transfers)
            NavigationStack { SyncView() }
                .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }.tag(AppTab.sync)
        }
        .onChange(of: model.requestedTab) { t in
            guard let t else { return }
            iosTab = t
            model.requestedTab = nil
        }
        .overlay(alignment: .top) { ArrivalBanner().animation(.easeInOut(duration: 0.3), value: model.arrivalNote) }
        #endif
    }
}

// MARK: - Shared bits

let encryptionExplainer = "Everything LocalFiles sends (file lists, files, clipboard, the PIN check) is encrypted with TLS, so others on the network can't read it. Each device has its own certificate, and a trusted device is refused if its certificate ever changes. The PIN itself never crosses the network."

/// Green "Encrypted" pill; tap or hover for details.
struct SecureBadge: View {
    var text = "Encrypted"
    @State private var show = false
    var body: some View {
        Button { show.toggle() } label: {
            // A tight HStack, not a Label: Label leaves a wide gap after the icon.
            HStack(spacing: 4) {
                Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold))
                Text(text).font(.caption.weight(.semibold)).lineLimit(1)
            }
                .padding(.leading, 8).padding(.trailing, 9).padding(.vertical, 3)
                .background(Capsule().fill(Color.green.opacity(0.18)))
                .foregroundStyle(Color(red: 0.09, green: 0.4, blue: 0.2))
        }
        .buttonStyle(.plain)
        .help(encryptionExplainer)
        .popover(isPresented: $show) { Text(encryptionExplainer).padding().frame(maxWidth: 320).fixedSize(horizontal: false, vertical: true) }
    }
}

/// A small (i) that explains a setting.
struct InfoButton: View {
    let text: String
    @State private var show = false
    init(_ text: String) { self.text = text }
    var body: some View {
        Button { show.toggle() } label: { Image(systemName: "info.circle").foregroundStyle(.secondary) }
            .buttonStyle(.borderless)
            .help(text)
            .popover(isPresented: $show) { Text(text).padding().frame(maxWidth: 320).fixedSize(horizontal: false, vertical: true) }
    }
}

// MARK: - Devices

/// A small green dot before the text.
/// A tight icon + text pair for small buttons (Label spreads them apart inside lists).
/// A small green pill that says how a device is connected.
struct LinkChip: View {
    let icon: String
    let text: String
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 9, weight: .bold))
            Text(text).font(.caption.weight(.semibold)).lineLimit(1)
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(Color.green.opacity(0.16)))
        .foregroundStyle(Color(red: 0.09, green: 0.45, blue: 0.2))
        .fixedSize()
    }
}

struct SmallAction: View {
    let icon: String
    let text: String
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).imageScale(.small)
            Text(text).lineLimit(1)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 4)
    }
}

struct StatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 6)).foregroundStyle(.green)
            configuration.title
        }
    }
}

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
            #if os(iOS)
            Section {
                PhoneActions()
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    .listRowBackground(Color.clear)
            }
            #else
            HStack {
                Text("All connections between your devices are private.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                SecureBadge()
            }
            #endif
            if let e = discovery.lastError {
                Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if discovery.scanning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning the network…").foregroundStyle(.secondary)
                }
            }
            let incomingOnly = model.connectedFrom.filter { c in !discovery.peers.contains { $0.id == c.clientId } }
            // Big "find devices" help only while nothing is found or connected; after that it moves to a small row.
            if discovery.peers.isEmpty && incomingOnly.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "wifi").font(.system(size: 36)).foregroundStyle(.secondary)
                    Text("Looking for devices…").font(.headline)
                    Text("Open LocalFiles on your other devices and turn on sharing. They need to be on the same Wi-Fi.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    #if os(iOS)
                    VStack(spacing: 8) {
                        Button { Task { await scan() } } label: {
                            Label("Scan network", systemImage: "magnifyingglass").lineLimit(1).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).disabled(discovery.scanning)
                        Button { askAddress = true } label: {
                            Label("Add by IP address", systemImage: "plus").lineLimit(1).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.large)
                    .frame(maxWidth: 320)
                    .padding(.top, 4)
                    #else
                    HStack {
                        Button("Add by IP…") { askAddress = true }
                        Button("Scan network") { Task { await scan() } }.disabled(discovery.scanning)
                    }.buttonStyle(.bordered)
                    #endif
                }
                .frame(maxWidth: .infinity).padding(.vertical, 24)
                #if os(iOS)
                .listRowBackground(Color.clear)
                #endif
            }
            let live = sortedPeers.filter { status($0) != nil }
            let others = sortedPeers.filter { status($0) == nil }
            if !live.isEmpty || !incomingOnly.isEmpty {
                Section {
                    ForEach(live) { p in peerRow(p) }
                    ForEach(incomingOnly, id: \.self) { c in
                        // It found us but we didn't find it: tap to look it up by its address and open it.
                        Button { Task { await openIncoming(c) } } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "desktopcomputer").font(.title2).frame(width: 40, height: 40)
                                    .background(Circle().fill(Color.green.opacity(0.18)))
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(c.name).font(.headline).lineLimit(1)
                                    HStack(spacing: 6) {
                                        LinkChip(icon: "arrow.down.left", text: "Connected to you")
                                        Text(c.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer()
                                if connecting == c.address { ProgressView().controlSize(.small) } else { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Connected")
                } footer: {
                    if model.clipboardEnabled && model.clipboardTargets > 0 {
                        Text("Clipboard is shared: copy on one, paste on the other.")
                    }
                }
            }
            if !others.isEmpty {
                Section(live.isEmpty && incomingOnly.isEmpty ? "Devices nearby" : "Other devices") {
                    ForEach(others) { p in peerRow(p) }
                }
            }
            #if os(iOS)
            Section {
                VStack(spacing: 14) {
                    if !(discovery.peers.isEmpty && incomingOnly.isEmpty) {
                        // Found or connected: finding more is a pair of small buttons, not the big empty-state ones.
                        HStack(spacing: 10) {
                            Button { Task { await scan() } } label: { SmallAction(icon: "magnifyingglass", text: "Scan network") }
                                .disabled(discovery.scanning)
                            Button { askAddress = true } label: { SmallAction(icon: "plus", text: "Add by IP") }
                        }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    }
                    SecureBadge(text: "Private and encrypted")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .listRowSeparator(.hidden)
            }
            .listRowBackground(Color.clear)
            #endif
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


    /// One device. Connected ones say in plain words which way files can go.
    @ViewBuilder func peerRow(_ p: PeerInfo) -> some View {
        let to = model.connectedTo.contains(p.id)
        let from = model.connectedFrom.contains { $0.clientId == p.id }
        Button { Task { await connect(p) } } label: {
            HStack(spacing: 14) {
                Image(systemName: p.symbol).font(.title2).frame(width: 40, height: 40)
                    .background(Circle().fill((to || from) ? Color.green.opacity(0.18) : Color.accentColor.opacity(0.15)))
                VStack(alignment: .leading, spacing: 5) {
                    Text(p.name).font(.headline).lineLimit(1)
                    HStack(spacing: 6) {
                        if to && from { LinkChip(icon: "arrow.left.arrow.right", text: "Both ways") }
                        else if to { LinkChip(icon: "checkmark", text: "Connected") }
                        else if from { LinkChip(icon: "arrow.down.left", text: "Connected to you") }
                        Text("\(p.platformLabel) · \(p.address)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if model.savedPeers[p.id] != nil {
                            Image(systemName: "checkmark.shield.fill").font(.caption).foregroundStyle(.secondary).accessibilityLabel("Trusted")
                        }
                    }
                    if let err = model.linkErrors[p.id], !to {
                        Text(err).font(.caption).foregroundStyle(.orange).lineLimit(2)
                    }
                }
                Spacer()
                if connecting == p.id { ProgressView().controlSize(.small) } else { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dropDestination(for: URL.self) { urls, _ in
            Task { await dropSend(urls, to: p) }
            return true
        }
        .contextMenu {
            if model.savedPeers[p.id] != nil { Button("Forget trust (ask for the PIN again)") { model.forgetSavedPeer(p.id) } }
            if p.manual { Button("Forget", role: .destructive) { model.forgetManualPeer(p) } }
        }
    }


    /// Connected devices first, then the rest by name.
    var sortedPeers: [PeerInfo] {
        discovery.peers.sorted { a, b in
            let ca = status(a) != nil, cb = status(b) != nil
            return ca != cb ? ca : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// A device that connected to us but that discovery hasn't found: add it by address, then open it.
    func openIncoming(_ c: FileServer.ActiveClient) async {
        connecting = c.address
        defer { connecting = nil }
        if let p = discovery.peers.first(where: { $0.id == c.clientId }) { connecting = nil; await connect(p); return }
        guard let p = await model.addManualPeer(c.address) else {
            alert = "\(c.name) didn't answer at \(c.address). Turn on sharing there to open it from here."
            return
        }
        connecting = nil
        await connect(p)
    }

    func status(_ p: PeerInfo) -> String? {
        let to = model.connectedTo.contains(p.id)
        let from = model.connectedFrom.contains { $0.clientId == p.id }
        switch (to, from) {
        case (true, true): return "Connected both ways"
        case (true, false): return "Connected"
        case (false, true): return "Connected to this device"
        default: return nil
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

    /// Signs in without a PIN where possible. Returns nil (after showing the PIN sheet or an alert) otherwise.
    func signIn(_ p: PeerInfo) async -> PeerClient? {
        pinError = nil
        connecting = p.id
        defer { connecting = nil }
        do {
            if let c = try await model.connectSilently(p) { return c }
        } catch let e as PeerError where e.status == 495 {
            alert = "\(p.name) is presenting a different identity than before. This happens if LocalFiles was reinstalled there, but it could also be another device pretending to be it. Right-click (or long-press) it and choose Forget trust to sign in again with the PIN."
            return nil
        } catch {
            pinError = error.localizedDescription
        }
        pinFor = p
        return nil
    }

    func connect(_ p: PeerInfo) async {
        if let _ = await signIn(p) { onOpen(p.id) }
    }

    func dropSend(_ urls: [URL], to p: PeerInfo) async {
        let c: PeerClient
        if let existing = model.clients[p.id] { c = existing } else {
            guard let fresh = await signIn(p) else { return }
            c = fresh
        }
        if let err = await model.send(urls, to: c) { alert = err }
    }

    func login(_ p: PeerInfo, pin: String, remember: Bool) async {
        connecting = p.id
        defer { connecting = nil }
        do {
            _ = try await model.login(p, pin: pin, remember: remember)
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
            Toggle("Trust this device: \(peer.name) won't ask for the PIN again", isOn: $remember)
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

    var clipboardHint: String {
        guard model.clipboardEnabled else { return "Text you copy appears on your connected devices instantly, and theirs here. Turn it on on both devices." }
        guard model.sharing else { return "Turn on sharing above too, so text copied on your other devices can arrive here." }
        let n = model.clipboardTargets
        #if os(iOS)
        let ios = " On iPhone, copied text arrives here automatically; use the clipboard button while browsing to send yours."
        #else
        let ios = ""
        #endif
        if n > 0 { return "Copies go to \(n) connected device\(n == 1 ? "" : "s") right away." + ios }
        return "Waiting for a connected device with clipboard sharing on. Open your other device once and turn on \"Trust this device\" so it stays connected." + ios
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Only your devices with the PIN can connect, and everything is encrypted.").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    SecureBadge()
                }
                Toggle(isOn: Binding(get: { model.sharing },
                                     set: { $0 ? model.startSharing() : model.stopSharing() })) {
                    VStack(alignment: .leading) {
                        Text(model.sharing ? "Sharing is on" : "Sharing is off").font(.headline)
                        Text(model.sharing
                             ? "Your other devices can see \"\(model.deviceName)\" and open it with the PIN."
                             : "Turn on so your other devices can browse this one, send files and clipboard to it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let e = model.serverError { Text(e).foregroundStyle(.red).font(.callout) }
            }
            Section("This device") {
                LabeledContent {
                    HStack {
                        TextField("Name", text: $name).onSubmit { model.setDeviceName(name) }.multilineTextAlignment(.trailing)
                        Button("Save") { model.setDeviceName(name) }.disabled(name == model.deviceName)
                    }
                } label: {
                    HStack(spacing: 4) { Text("Name"); InfoButton("How this device appears on your other devices.") }
                }
                LabeledContent {
                    HStack {
                        Text(model.pin).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                        Button("Change") { newPin = model.pin; editingPin = true }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("PIN")
                        InfoButton("Another device needs this PIN the first time it connects. If it turns on \"Trust this device\" it won't ask again. Changing the PIN signs out everyone who used it, but trusted devices stay trusted.")
                    }
                }
                if model.sharing {
                    DisclosureGroup("Address (for Add by IP)") {
                        ForEach(model.addresses, id: \.self) { a in
                            Text("\(a):\(String(model.port))").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle(isOn: Binding(get: { model.clipboardEnabled }, set: model.setClipboardEnabled)) {
                    HStack(spacing: 4) {
                        Text("Share clipboard")
                        InfoButton("Text you copy here appears on your connected devices right away, and text copied there appears here. Turn it on on each device. Text only, up to 1 MB.")
                    }
                }
                Text(clipboardHint).font(.caption).foregroundStyle(.secondary)
            }
            #if os(iOS)
            Section {
                Toggle(isOn: Binding(get: { Settings.saveReceivedToPhotos }, set: { Settings.saveReceivedToPhotos = $0; model.objectWillChange.send() })) {
                    HStack(spacing: 4) {
                        Text("Save received photos to Photos")
                        InfoButton("Photos and videos your other devices send to this \(deviceKind) are also added to your Photos library, so other apps can use them. They stay in Shared files too.")
                    }
                }
            }
            #endif
            Section {
                ForEach(model.sharedFolders, id: \.self) { f in
                    HStack {
                        Label(f, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Toggle("Read-only", isOn: Binding(get: { model.readOnlyFolders.contains(f) }, set: { model.setReadOnly(f, $0) }))
                            .fixedSize()
                    }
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
                Text("Add, see and remove shared files on the Share screen.").font(.callout).foregroundStyle(.secondary)
                #endif
            } header: {
                HStack(spacing: 4) {
                    Text("Shared folders")
                    #if os(macOS)
                    InfoButton("Other devices can browse everything inside these folders, and nothing outside them. Turn on Read-only to let them look and download, but not add, change or delete.")
                    #else
                    InfoButton("\(deviceKind) apps can only share their own folder: Files › On My \(deviceKind) › LocalFiles. Keep LocalFiles open while another device starts downloading; once files are moving they keep going with the screen locked.")
                    #endif
                }
            }
            Section {
                if model.connectedClients.isEmpty { Text("Nobody right now").foregroundStyle(.secondary) }
                ForEach(model.connectedClients, id: \.self) { c in
                    Label(c, systemImage: "circle.fill").labelStyle(StatusLabelStyle())
                }
            } header: {
                HStack(spacing: 4) { Text("Connected to this device now"); InfoButton("Devices signed in here at the moment. Connected apps check in every 15 seconds.") }
            }
            Section {
                if model.trusted.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                ForEach(model.trusted) { t in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(t.clientName)
                            Text("Last seen \(t.lastSeen.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) { model.removeTrusted(t.clientId) }
                    }
                }
            } header: {
                HStack(spacing: 4) { Text("Trusted devices"); InfoButton("These devices entered the PIN once and chose to be remembered, so they connect without it. Remove one to make it ask for the PIN again.") }
            }
            if !model.activity.isEmpty {
                Section {
                    DisclosureGroup("Recent activity") {
                        ForEach(Array(model.activity.prefix(30).enumerated()), id: \.offset) { Text($0.element).font(.callout) }
                    }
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
            Image(systemName: t.origin == .peerSent ? "tray.and.arrow.down" : t.isDownload ? "arrow.down.circle" : "arrow.up.circle")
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
        #if os(iOS)
        .sheet(item: Binding(get: { preview.map(PreviewItem.init) }, set: { preview = $0?.url })) { item in
            QuickLookSheet(url: item.url).ignoresSafeArea()
        }
        #else
        .quickLookPreview($preview)
        #endif
    }
}


// MARK: - Send picker (Share menu, Services, Open With)

struct SendPicker: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var discovery: Discovery
    let urls: [URL]
    var syncMode = false
    @State private var pinFor: PeerInfo?
    @State private var pinError: String?
    @State private var busy: String?
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(syncMode ? "Keep \"\(urls[0].lastPathComponent)\" in sync with:"
                 : urls.count == 1 ? "Send \"\(urls[0].lastPathComponent)\" to:" : "Send \(urls.count) items to:").font(.headline)
            if syncMode {
                Text("A \"\(AppModel.syncFolderName)/\(urls[0].lastPathComponent)\" folder is created on that device and kept in step with this one.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if discovery.peers.isEmpty {
                Text("Looking for devices… Turn on sharing on the other device.").foregroundStyle(.secondary)
            }
            ForEach(discovery.peers) { p in
                Button { Task { await send(p) } } label: {
                    HStack {
                        Image(systemName: p.symbol)
                        Text(p.name)
                        Spacer()
                        if busy == p.id { ProgressView().controlSize(.small) }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(busy != nil)
            }
            if let message { Text(message).font(.callout).foregroundStyle(.red) }
            #if os(iOS)
            if !syncMode {
                Text("Sending keeps going if you lock your \(deviceKind). Follow it in Transfers.").font(.caption).foregroundStyle(.secondary)
            }
            #endif
            HStack { Spacer(); Button("Cancel") { model.cleanOutbox(model.pendingSend); model.pendingSend = []; model.pendingSyncFolder = nil; dismiss() } }
        }
        .padding(24)
        .frame(minWidth: 340)
        .sheet(item: $pinFor) { p in
            PinSheet(peer: p, error: pinError) { pin, remember in
                pinFor = nil
                Task {
                    do {
                        let c = try await model.login(p, pin: pin, remember: remember)
                        await finish(c)
                    } catch { pinError = error.localizedDescription; pinFor = p }
                }
            }
        }
    }

    func send(_ p: PeerInfo) async {
        busy = p.id
        defer { busy = nil }
        do {
            if let c = try await model.connectSilently(p) { await finish(c); return }
        } catch { message = error.localizedDescription; return }
        pinFor = p
    }

    func finish(_ c: PeerClient) async {
        if syncMode {
            let folder = urls[0]
            do {
                try await model.quickSync(folder, with: c)
                model.pendingSyncFolder = nil
                dismiss()
            } catch { message = error.localizedDescription }
            return
        }
        let list = urls
        model.pendingSend = []
        dismiss()
        let scoped = list.map { $0.startAccessingSecurityScopedResource() }
        defer { for (u, s) in zip(list, scoped) where s { u.stopAccessingSecurityScopedResource() } }
        _ = await model.send(list, to: c)
    }
}

// MARK: - Sync

struct SyncView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List {
            Section {
                if model.syncPairs.isEmpty {
                    Text("No synced folders yet. Open a device, go to a folder and choose Sync this folder.").foregroundStyle(.secondary)
                }
                ForEach(model.syncPairs) { p in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(URL(fileURLWithPath: p.localPath).lastPathComponent)  ⇄  \(p.peerName)").font(.headline)
                            Spacer()
                            Toggle("On", isOn: Binding(get: { p.enabled }, set: { model.setSyncEnabled(p.id, $0) })).labelsHidden()
                        }
                        Text("\(p.localPath)  ⇄  \(p.rootName)/\(p.remotePath)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Text(p.enabled ? ((p.lastSync.map { "Last synced \($0.formatted(date: .omitted, time: .shortened)). " } ?? "") + (p.lastResult ?? "Waiting for first sync")) : "Paused")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .contextMenu {
                        #if os(macOS)
                        Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: p.localPath)) }
                        #endif
                        Button("Stop syncing", role: .destructive) { model.removeSyncPair(p.id) }
                    }
                    .swipeActions { Button("Stop", role: .destructive) { model.removeSyncPair(p.id) } }
                }
            } footer: {
                Text("Changes go both ways every 30 seconds while both devices are on the network\(LFProtocol.platform == "ios" ? " and LocalFiles is open" : ""). If a file changed on both sides, both copies are kept. Stopping a sync deletes nothing.")
            }
        }
        .navigationTitle("Folder sync")
        .toolbar {
            Button { Task { await model.syncAll() } } label: {
                if model.syncing { ProgressView().controlSize(.small) } else { Label("Sync now", systemImage: "arrow.triangle.2.circlepath") }
            }.disabled(model.syncing || model.syncPairs.isEmpty)
        }
    }
}
