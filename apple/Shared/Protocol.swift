import Foundation

/// Wire protocol constants shared by every LocalFiles app (see docs/PROTOCOL.md).
enum LFProtocol {
    static let appId = "localfiles"
    static let version = 1
    static let defaultPort: UInt16 = 47862
    static let serviceType = "_localfiles._tcp"

    static var platform: String {
        #if os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }
}

/// A device on the network running LocalFiles.
struct PeerInfo: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var platform: String
    var host: String
    var port: Int
    var manual = false

    var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    var baseURL: URL {
        var c = URLComponents()
        c.scheme = "http"
        c.host = host
        c.port = port
        return c.url!
    }

    var platformLabel: String {
        switch platform {
        case "macos": return "Mac"
        case "windows": return "Windows"
        case "ios": return "iPhone / iPad"
        case "android": return "Android"
        case "linux": return "Linux"
        default: return "Device"
        }
    }

    var symbol: String {
        switch platform {
        case "macos": return "laptopcomputer"
        case "ios", "android": return "iphone"
        default: return "desktopcomputer"
        }
    }
}

struct InfoResponse: Codable {
    let app: String
    let `protocol`: Int
    let id: String
    let name: String
    let platform: String
}

/// One file or folder on a remote device. `path` is relative to the shared folder, '/'-separated.
struct RemoteEntry: Codable, Identifiable, Hashable {
    var name: String
    var path: String
    var dir: Bool
    var size: Int64
    var mtime: Int64?

    var id: String { path }
    var hidden: Bool { name.hasPrefix(".") }
    var modified: Date? { mtime.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    var parentPath: String {
        guard let i = path.lastIndex(of: "/") else { return "" }
        return String(path[..<i])
    }

    var symbol: String {
        if dir { return "folder.fill" }
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "gif", "heic", "webp", "bmp": return "photo"
        case "mp4", "mov", "mkv", "avi", "webm": return "film"
        case "mp3", "wav", "m4a", "flac", "aac": return "music.note"
        case "pdf": return "doc.richtext"
        case "zip", "rar", "7z", "tar", "gz", "dmg", "iso": return "doc.zipper"
        default: return "doc"
        }
    }
}

struct RemoteRoot: Codable, Identifiable, Hashable {
    var id: String
    var name: String
}

enum Fmt {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }

    static func date(_ d: Date?) -> String {
        guard let d else { return "" }
        let f = DateFormatter()
        if Calendar.current.isDateInToday(d) {
            f.dateFormat = "'Today' HH:mm"
        } else {
            f.dateFormat = "yyyy-MM-dd"
        }
        return f.string(from: d)
    }

    static func joinRel(_ a: String, _ b: String) -> String {
        a.isEmpty ? b : (b.isEmpty ? a : "\(a)/\(b)")
    }
}
