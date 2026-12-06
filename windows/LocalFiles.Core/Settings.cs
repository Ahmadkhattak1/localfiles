using System.Security.Cryptography;
using System.Text.Json;

namespace LocalFiles.Core;

/// Persistent settings, stored as JSON in the user's app-data folder.
public sealed class Settings
{
    public string DeviceId { get; set; } = Convert.ToHexString(RandomNumberGenerator.GetBytes(6)).ToLowerInvariant();
    public string DeviceName { get; set; } = Environment.MachineName;
    public string Pin { get; set; } = RandomNumberGenerator.GetInt32(0, 1_000_000).ToString("D6");
    public bool SharingEnabled { get; set; }
    public bool AllowUploads { get; set; } = true;
    public bool ShowHidden { get; set; }
    public List<string> SharedFolders { get; set; } =
        [Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)];
    public List<string> ManualPeers { get; set; } = [];
    public Dictionary<string, string> SavedPins { get; set; } = [];
    public string? DownloadFolder { get; set; }

    static string Dir => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "LocalFiles");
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
