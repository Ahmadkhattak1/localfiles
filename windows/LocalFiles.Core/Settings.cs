using System.Security.Cryptography;
using System.Text.Json;

namespace LocalFiles.Core;

public sealed class SavedPeer
{
    public string Fingerprint { get; set; } = "";
    public string DeviceKey { get; set; } = "";
    public string Name { get; set; } = "";
}

/// Persistent settings, stored as JSON in the user's app-data folder.
public sealed class Settings
{
    public string DeviceId { get; set; } = Convert.ToHexString(RandomNumberGenerator.GetBytes(6)).ToLowerInvariant();
    public string DeviceName { get; set; } = Environment.MachineName;
    public string Pin { get; set; } = RandomNumberGenerator.GetInt32(0, 1_000_000).ToString("D6");
    public bool SharingEnabled { get; set; }
    public bool ClipboardEnabled { get; set; }
    public bool ShowHidden { get; set; }
    public List<string> SharedFolders { get; set; } =
        [Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)];
    public List<string> ManualPeers { get; set; } = [];
    /// Folders (from SharedFolders) that others may only read.
    public List<string> ReadOnlyFolders { get; set; } = [];
    /// Devices that may sign in here without the PIN.
    public List<TrustedDevice> TrustedDevices { get; set; } = [];
    /// Devices we signed in to with "remember": their pinned fingerprint and our device key.
    public Dictionary<string, SavedPeer> SavedPeers { get; set; } = [];
    public List<SyncPair> SyncPairs { get; set; } = [];
    public string? DownloadFolder { get; set; }

    public static string Dir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "LocalFiles");
    static string File_ => Path.Combine(Dir, "settings.json");

    public static Settings Load()
    {
        try
        {
            if (File.Exists(File_))
                return JsonSerializer.Deserialize<Settings>(File.ReadAllText(File_)) ?? new Settings();
        }
        catch { }
        var s = new Settings();
        s.Save();
        return s;
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Dir);
            var tmp = File_ + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
            File.Move(tmp, File_, true);
        }
        catch { }
    }

    public static string CertPath => Path.Combine(Dir, "identity.pfx");
    public static string SyncStatePath(string pairId) => Path.Combine(Dir, "sync", pairId + ".json");

    public string DownloadsPath
    {
        get
        {
            if (!string.IsNullOrEmpty(DownloadFolder)) return DownloadFolder;
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(home, "Downloads");
        }
    }
}
