using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

namespace LocalFiles.Core;

/// This device's TLS certificate (see docs/PROTOCOL.md section 1). Created once, kept forever.
public static class Identity
{
    /// Loads the certificate stored at pfxPath, or creates and stores a new one.
    public static X509Certificate2 LoadOrCreate(string pfxPath, string deviceId)
    {
        try
        {
            if (File.Exists(pfxPath)) return Load(File.ReadAllBytes(pfxPath));
        }
        catch { /* unreadable: make a new one */ }
        var pfx = CreatePfx(deviceId);
        Directory.CreateDirectory(Path.GetDirectoryName(pfxPath)!);
        File.WriteAllBytes(pfxPath, pfx);
        return Load(pfx);
    }

    // Windows SChannel can't use an ephemeral key for a server, so always go through a PFX.
    static X509Certificate2 Load(byte[] pfx) =>
        new(pfx, (string?)null, OperatingSystem.IsWindows() ? X509KeyStorageFlags.UserKeySet : X509KeyStorageFlags.Exportable);

    public static byte[] CreatePfx(string deviceId)
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var req = new CertificateRequest($"CN={deviceId}, O=LocalFiles", key, HashAlgorithmName.SHA256);
        var serial = RandomNumberGenerator.GetBytes(16);
        serial[0] &= 0x7f;
        var now = DateTimeOffset.UtcNow;
        using var cert = req.Create(req.SubjectName, X509SignatureGenerator.CreateForECDsa(key), now.AddDays(-1), now.AddYears(20), serial);
        using var withKey = cert.CopyWithPrivateKey(key);
        return withKey.Export(X509ContentType.Pkcs12);
    }

    /// Lowercase hex SHA-256 of the certificate's DER bytes.
    public static string Fingerprint(X509Certificate cert) =>
        Convert.ToHexString(SHA256.HashData(cert.GetRawCertData())).ToLowerInvariant();
}
