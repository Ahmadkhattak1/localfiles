import CryptoKit
import Foundation
import Security

/// This device's TLS certificate (docs/PROTOCOL.md section 1): a self-signed ECDSA P-256 certificate,
/// made once and kept in Application Support. The private key never goes into the keychain.
enum Identity {
    struct Stored: Codable { let key: Data; let cert: Data }

    static var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalFiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("identity.json")
    }

    /// Loads (or creates and saves) the identity at `url`. Returns the SecIdentity, the certificate DER and its fingerprint.
    static func loadOrCreate(at url: URL = storeURL, deviceId: String) throws -> (identity: SecIdentity, cert: Data, fingerprint: String) {
        var stored: Stored?
        if let d = try? Data(contentsOf: url) { stored = try? JSONDecoder().decode(Stored.self, from: d) }
        if stored == nil {
            let key = P256.Signing.PrivateKey()
            let cert = try makeCertificate(key: key, deviceId: deviceId)
            stored = Stored(key: key.rawRepresentation, cert: cert)
            let data = try JSONEncoder().encode(stored!)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            #endif
        }
        let s = stored!
        let key = try P256.Signing.PrivateKey(rawRepresentation: s.key)
        return (try secIdentity(key: key, certDER: s.cert), s.cert, fingerprint(s.cert))
    }

    /// Lowercase hex SHA-256 of the certificate's DER bytes.
    static func fingerprint(_ certDER: Data) -> String {
        SHA256.hash(data: certDER).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ cert: SecCertificate) -> String {
        fingerprint(SecCertificateCopyData(cert) as Data)
    }

    // MARK: SecIdentity without the keychain

    private typealias CreateFn = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?

    struct IdentityError: LocalizedError {
        let errorDescription: String?
    }

    static func secIdentity(key: P256.Signing.PrivateKey, certDER: Data) throws -> SecIdentity {
        guard let cert = SecCertificateCreateWithData(nil, certDER as CFData) else {
            throw IdentityError(errorDescription: "The stored certificate is damaged")
        }
        var err: Unmanaged<CFError>?
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256,
        ]
        guard let secKey = SecKeyCreateWithData(key.x963Representation as CFData, attrs as CFDictionary, &err) else {
            throw IdentityError(errorDescription: "Could not load the private key: \(err?.takeRetainedValue().localizedDescription ?? "")")
        }
        // SecIdentityCreate pairs a certificate with an in-memory key. It's exported by Security.framework on
        // macOS and iOS but not in the public headers, so look it up at run time.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "SecIdentityCreate") else {
            throw IdentityError(errorDescription: "This system can't create a TLS identity")
        }
        let create = unsafeBitCast(sym, to: CreateFn.self)
        guard let identity = create(kCFAllocatorDefault, cert, secKey)?.takeRetainedValue() else {
            throw IdentityError(errorDescription: "Could not create the TLS identity")
        }
        return identity
    }

    // MARK: X.509 certificate, DER by hand

    private static func len(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    private static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] { [tag] + len(content.count) + content }
    private static func seq(_ parts: [UInt8]...) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }
    private static func set(_ parts: [UInt8]...) -> [UInt8] { tlv(0x31, parts.flatMap { $0 }) }
    private static func int(_ bytes: [UInt8]) -> [UInt8] {
        var b = Array(bytes.drop(while: { $0 == 0 }))
        if b.isEmpty { b = [0] }
        if b[0] & 0x80 != 0 { b.insert(0, at: 0) }
        return tlv(0x02, b)
    }
    private static func bitString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x03, [0] + bytes) }
    private static func utf8(_ s: String) -> [UInt8] { tlv(0x0C, Array(s.utf8)) }

    private static let oidEcdsaSha256: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
    private static let oidEcPublicKey: [UInt8] = [0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
    private static let oidP256: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
    private static let oidCN: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x03]
    private static let oidO: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x0A]

    private static func time(_ d: Date) -> [UInt8] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: d).year ?? 2000
        if year < 2050 {
            f.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Array(f.string(from: d).utf8))
        }
        f.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Array(f.string(from: d).utf8))
    }

    static func makeCertificate(key: P256.Signing.PrivateKey, deviceId: String) throws -> Data {
        var serial = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial)
        serial[0] &= 0x7f
        serial[0] |= 0x01
        let name = seq(set(seq(oidCN, utf8(deviceId))), set(seq(oidO, utf8("LocalFiles"))))
        let now = Date()
        let spki = seq(seq(oidEcPublicKey, oidP256), bitString(Array(key.publicKey.x963Representation)))
        let tbs = seq(
            tlv(0xA0, int([2])),
            int(serial),
            seq(oidEcdsaSha256),
            name,
            seq(time(now.addingTimeInterval(-86400)), time(now.addingTimeInterval(20 * 365.25 * 86400))),
            name,
            spki
        )
        let sig = try key.signature(for: Data(tbs)).derRepresentation
        return Data(seq(tbs, seq(oidEcdsaSha256), bitString(Array(sig))))
    }
}
