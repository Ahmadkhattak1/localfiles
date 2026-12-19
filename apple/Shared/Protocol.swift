import Foundation

/// Wire protocol constants shared by every LocalFiles app (see docs/PROTOCOL.md).
enum LFProtocol {
    static let appId = "localfiles"
    static let version = 2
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
    var fingerprint = ""
    var features: [String] = []

    func has(_ feature: String) -> Bool { features.contains(feature) }

    var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    var baseURL: URL {
        var c = URLComponents()
        c.scheme = "https"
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
    let fingerprint: String?
    let features: [String]?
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
    var readOnly: Bool = false

    enum CodingKeys: String, CodingKey { case id, name, readOnly }
    init(id: String, name: String, readOnly: Bool = false) { self.id = id; self.name = name; self.readOnly = readOnly }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    }
}

/// A device that signed in with the PIN and asked to be remembered (docs/PROTOCOL.md section 5).
struct TrustedDevice: Codable, Identifiable, Hashable {
    var clientId: String
    var clientName: String
    var deviceKey: String
    var addedAt: Date
    var lastSeen: Date
    var id: String { clientId }
}

/// A device we signed in to with "trust": its pinned certificate fingerprint and our device key.
struct SavedPeer: Codable, Hashable {
    var fingerprint: String
    var deviceKey: String
    var name: String
}

enum MimeTypes {
    static func of(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "m4v": return "video/x-m4v"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain; charset=utf-8"
        case "json": return "application/json"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    static let previewable: Set<String> = ["jpg", "jpeg", "png", "gif", "bmp", "webp", "heic", "tif", "tiff",
                                            "mp4", "mov", "m4v", "mkv", "avi", "webm", "pdf"]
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

/// "iPhone", "iPad" or "Mac", for text that names this device. Safe to read from any thread.
let deviceKind: String = {
    #if os(iOS)
    var u = utsname()
    uname(&u)
    var model = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { model = sim }
    return model.hasPrefix("iPad") ? "iPad" : "iPhone"
    #else
    return "Mac"
    #endif
}()
