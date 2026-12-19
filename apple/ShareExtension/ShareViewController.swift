import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// "Share › LocalFiles" from Photos or any app: copies the items into LocalFiles' shared files,
/// so your other devices can see and download them.
///
/// The extension can't reach the app's own folder, so it drops the files in the shared App Group
/// inbox and opens LocalFiles, which moves them into its shared folder (it also checks the inbox
/// every time it opens, in case iOS doesn't let the extension open it).
final class ShareViewController: UIViewController {
    static let appGroup = "group.com.ahmadkhattak.localfiles"
    private let state = ShareState()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareSheetView(state: state, done: { [weak self] in self?.finish() }))
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        Task { await run() }
    }

    private func providers() -> [NSItemProvider] {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        return items.flatMap { $0.attachments ?? [] }
    }

    @MainActor
    private func run() async {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup) else {
            state.phase = .failed("LocalFiles couldn't save here. Open LocalFiles once, then try again.")
            return
        }
        let list = providers()
        state.total = list.count
        // A batch folder that only becomes visible to the app once every file is in it.
        let inbox = group.appendingPathComponent("Inbox", isDirectory: true)
        let staging = group.appendingPathComponent("Incoming-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var saved = 0
        for p in list {
            if await Self.save(p, into: staging) { saved += 1 }
            state.done += 1
        }
        guard saved > 0 else {
            try? FileManager.default.removeItem(at: staging)
            state.phase = .failed("Nothing here could be added. LocalFiles takes photos, videos and files.")
            return
        }
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try? FileManager.default.moveItem(at: staging, to: inbox.appendingPathComponent(UUID().uuidString, isDirectory: true))
        state.saved = saved
        if await openApp() {
            finish()
        } else {
            state.phase = .saved
        }
    }

    /// Copies one shared item into `dir`. Returns false if it isn't a file we can copy.
    private static func save(_ p: NSItemProvider, into dir: URL) async -> Bool {
        let order: [UTType] = [.movie, .image, .pdf, .data, .item]
        guard let type = order.first(where: { t in p.registeredTypeIdentifiers.contains { UTType($0)?.conforms(to: t) == true } }),
              let id = p.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: type) == true }) else { return false }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            _ = p.loadFileRepresentation(forTypeIdentifier: id) { url, _ in
                guard let url else { cont.resume(returning: false); return }
                var name = url.lastPathComponent
                if let suggested = p.suggestedName, !suggested.isEmpty {
                    let ext = url.pathExtension
                    name = (suggested as NSString).pathExtension.isEmpty && !ext.isEmpty ? "\(suggested).\(ext)" : suggested
                }
                let dest = freeName(dir, name)
                cont.resume(returning: (try? FileManager.default.copyItem(at: url, to: dest)) != nil)
            }
        }
    }

    private static func freeName(_ dir: URL, _ name: String) -> URL {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var candidate = dir.appendingPathComponent(name)
        var i = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)")
            i += 1
        }
        return candidate
    }

    /// Opens LocalFiles so it puts the files on the network right away.
    @MainActor
    private func openApp() async -> Bool {
        guard let url = URL(string: "localfiles://share-inbox") else { return false }
        var responder: UIResponder? = self
        while let r = responder {
            if let app = r as? UIApplication {
                return await withCheckedContinuation { cont in
                    app.open(url, options: [:]) { ok in cont.resume(returning: ok) }
                }
            }
            responder = r.next
        }
        return false
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor
final class ShareState: ObservableObject {
    enum Phase: Equatable { case working, saved, failed(String) }
    @Published var phase = Phase.working
    @Published var done = 0
    @Published var total = 0
    @Published var saved = 0
}

struct ShareSheetView: View {
    @ObservedObject var state: ShareState
    let done: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            switch state.phase {
            case .working:
                ProgressView(value: Double(state.done), total: Double(max(state.total, 1)))
                    .frame(maxWidth: 260)
                Text("Adding \(state.total) item\(state.total == 1 ? "" : "s") to LocalFiles…").font(.headline)
            case .saved:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
                Text("Added \(state.saved) item\(state.saved == 1 ? "" : "s")").font(.headline)
                Text("Open LocalFiles to put them on the network for your other devices.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Done", action: done).buttonStyle(.borderedProminent).controlSize(.large)
            case let .failed(message):
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.orange)
                Text(message).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Button("Close", action: done).buttonStyle(.bordered).controlSize(.large)
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}
