import Foundation
import SwiftUI
import CryptoKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Quiet updates from GitHub Releases. Checks once a little after launch and then once a day while the app
/// keeps running. Never shows a dialog and never complains when offline: when a newer version exists, the
/// sidebar shows a small "Update" card. On the Mac one click downloads the .dmg, swaps the app in place and
/// reopens it. iPhone apps can't replace themselves, so there it only links to the release.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    static let repo = "Ahmadkhattak1/localfiles"

    enum Phase: Equatable { case idle, available, downloading, installing, failed }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var latest: String?
    @Published private(set) var progress: Double = 0
    private(set) var releasePage = URL(string: "https://github.com/\(repo)/releases/latest")!

    let current: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    private var started = false
    private var timer: Timer?
    private var asset: (url: URL, size: Int, digest: String?)?

    func start() {
        guard !started else { return }
        started = true
        Task { try? await Task.sleep(nanoseconds: 20_000_000_000); await check() }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
    }

    func check() async {
        guard phase != .downloading, phase != .installing else { return }
        do {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("LocalFiles/\(current)", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 20
            let (data, res) = try await URLSession.shared.data(for: req)
            guard (res as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  Self.isNewer(tag, than: current) else { return }
            if let page = (json["html_url"] as? String).flatMap(URL.init(string:)) { releasePage = page }
            asset = nil
            for a in json["assets"] as? [[String: Any]] ?? [] {
                guard let name = a["name"] as? String, name.hasSuffix("-macOS.dmg"),
                      let u = (a["browser_download_url"] as? String).flatMap(URL.init(string:)) else { continue }
                asset = (u, a["size"] as? Int ?? 0, a["digest"] as? String)
            }
            latest = Self.clean(tag)
            phase = .available
        } catch {
            // Offline or rate limited: try again next launch, say nothing.
        }
    }

    /// The card's action.
    func updateNow() {
        #if os(macOS)
        guard phase != .downloading, phase != .installing else { return }
        if phase == .failed || asset == nil { NSWorkspace.shared.open(releasePage); return }
        Task { await install() }
        #else
        UIApplication.shared.open(releasePage)
        #endif
    }

    #if os(macOS)
    private func install() async {
        guard let asset else { return }
        progress = 0
        phase = .downloading
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LocalFiles-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dmg = dir.appendingPathComponent("LocalFiles.dmg")
            try await download(asset.url, to: dmg, size: asset.size)
            if let d = asset.digest, d.hasPrefix("sha256:") {
                let hash = SHA256.hash(data: try Data(contentsOf: dmg)).map { String(format: "%02x", $0) }.joined()
                guard hash == d.dropFirst(7).lowercased() else { throw UpdateError("The download didn't match the release.") }
            }
            phase = .installing
            let target = URL(fileURLWithPath: Bundle.main.bundlePath)
            let parent = target.deletingLastPathComponent().path
            guard FileManager.default.isWritableFile(atPath: parent), !parent.contains("/AppTranslocation/") else {
                // Can't replace the app where it lives (e.g. run from the disk image): hand over the .dmg.
                NSWorkspace.shared.open(dmg)
                phase = .available
                return
            }
            let staged = try await Task.detached { try Self.unpack(dmg, into: dir) }.value
            try Self.relaunch(replacing: target, with: staged)
        } catch {
            NSLog("LocalFiles update failed: \(error)")
            phase = .failed
        }
    }

    private func download(_ url: URL, to file: URL, size: Int) async throws {
        var req = URLRequest(url: url)
        req.setValue("LocalFiles/\(current)", forHTTPHeaderField: "User-Agent")
        let (bytes, res) = try await URLSession.shared.bytes(for: req)
        guard (res as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("Download failed.") }
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }
        var buf = Data(capacity: 1 << 16)
        var done = 0
        for try await b in bytes {
            buf.append(b)
            if buf.count >= 1 << 16 {
                try out.write(contentsOf: buf)
                done += buf.count
                buf.removeAll(keepingCapacity: true)
                if size > 0 { progress = Double(done) / Double(size) }
            }
        }
        try out.write(contentsOf: buf)
        done += buf.count
        if size > 0 && done != size { throw UpdateError("The download was incomplete.") }
    }

    /// Mounts the .dmg, copies LocalFiles.app out of it and unmounts. Returns the staged app.
    nonisolated private static func unpack(_ dmg: URL, into dir: URL) throws -> URL {
        let mount = dir.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path])
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        guard let app = try FileManager.default.contentsOfDirectory(atPath: mount.path).first(where: { $0.hasSuffix(".app") })
        else { throw UpdateError("No app in the download.") }
        let staged = dir.appendingPathComponent("LocalFiles.app")
        try run("/usr/bin/ditto", [mount.appendingPathComponent(app).path, staged.path])
        return staged
    }

    /// Swaps the app bundle once this process has quit, then opens the new one.
    private static func relaunch(replacing target: URL, with staged: URL) throws {
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        rm -rf "$2.old"
        if mv "$2" "$2.old" && mv "$3" "$2"; then rm -rf "$2.old"; else [ -d "$2" ] || mv "$2.old" "$2"; fi
        xattr -dr com.apple.quarantine "$2" 2>/dev/null
        open "$2"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", String(ProcessInfo.processInfo.processIdentifier), target.path, staged.path]
        try p.run()
        NSApp.terminate(nil)
    }

    @discardableResult
    nonisolated private static func run(_ tool: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateError("\(tool) failed (\(p.terminationStatus)).") }
        return p.terminationStatus
    }
    #endif

    nonisolated static func clean(_ tag: String) -> String {
        var s = tag.trimmingCharacters(in: .whitespaces)
        if s.first == "v" || s.first == "V" { s.removeFirst() }
        return String(s.prefix { $0 != "-" && $0 != "+" })
    }

    nonisolated static func isNewer(_ tag: String, than current: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            let p = clean(v).split(separator: ".").map { Int($0) ?? 0 }
            return p + Array(repeating: 0, count: max(0, 3 - p.count))
        }
        let a = parts(tag), b = parts(current)
        for (x, y) in zip(a, b) where x != y { return x > y }
        return false
    }
}

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

/// The small card in the sidebar (Mac) or above the device list (iPhone). Hidden unless there's an update.
struct UpdateCard: View {
    @ObservedObject var updater = Updater.shared

    var body: some View {
        if updater.phase != .idle, let v = updater.latest {
            Button { updater.updateNow() } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Label(title(v), systemImage: "arrow.down.circle.fill").font(.callout.weight(.semibold))
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    if updater.phase == .downloading {
                        ProgressView(value: updater.progress).progressViewStyle(.linear)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .disabled(updater.phase == .downloading || updater.phase == .installing)
            .help("You have \(updater.current).")
        }
    }

    private func title(_ v: String) -> String {
        switch updater.phase {
        case .downloading: return "Downloading \(v)…"
        case .installing: return "Installing \(v)…"
        case .failed: return "Update didn't finish"
        default:
            #if os(macOS)
            return "Update to \(v)"
            #else
            return "Version \(v) is out"
            #endif
        }
    }

    private var subtitle: String {
        switch updater.phase {
        case .downloading: return "\(Int(updater.progress * 100))%"
        case .installing: return "LocalFiles will reopen in a moment"
        case .failed: return "Click to get it from GitHub instead"
        default:
            #if os(macOS)
            return "Click to install and restart"
            #else
            return "Tap to see it on GitHub"
            #endif
        }
    }
}
