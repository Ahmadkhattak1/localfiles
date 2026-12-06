using System.Text.Json;
using System.Text.Json.Serialization;

namespace LocalFiles.Core;

/// Wire protocol constants shared by every LocalFiles app (see docs/PROTOCOL.md).
public static class Protocol
{
    public const string AppId = "localfiles";
    public const int Version = 2;
    public const int DefaultPort = 47862;
    public const string ServiceType = "_localfiles._tcp";

    public static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
    };
}

/// A device on the network running LocalFiles.
public sealed record PeerInfo(string Id, string Name, string Platform, string Host, int Port, bool Manual = false,
    string Fingerprint = "", string[]? Features = null)
{
    public bool Has(string feature) => Features?.Contains(feature) == true;
    public string Address => Host.Contains(':') ? $"[{Host}]:{Port}" : $"{Host}:{Port}";
    public Uri BaseUri => new UriBuilder("https", Host, Port).Uri;

    public string PlatformLabel => Platform switch
    {
        "macos" => "Mac",
        "windows" => "Windows",
        "ios" => "iPhone / iPad",
        "android" => "Android",
        "linux" => "Linux",
        _ => "Device",
    };
}

public sealed record InfoResponse(string App, int Protocol, string Id, string Name, string Platform, string? Fingerprint, string[]? Features);

/// One file or folder on a remote device. Path is relative to the shared folder, '/'-separated.
public sealed class RemoteEntry
{
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("path")] public string Path { get; set; } = "";
    [JsonPropertyName("dir")] public bool IsDir { get; set; }
    [JsonPropertyName("size")] public long Size { get; set; }
    [JsonPropertyName("mtime")] public long? MTime { get; set; }

    [JsonIgnore] public bool Hidden => Name.StartsWith('.');
    [JsonIgnore] public DateTime? Modified => MTime is long ms ? DateTimeOffset.FromUnixTimeMilliseconds(ms).LocalDateTime : null;
    [JsonIgnore] public string ParentPath => Path.Contains('/') ? Path[..Path.LastIndexOf('/')] : "";
}

public sealed record RemoteRoot(string Id, string Name, bool ReadOnly = false);

public static class Format
{
    public static string Bytes(long b)
    {
        if (b < 1024) return $"{b} B";
        string[] u = ["KB", "MB", "GB", "TB"];
        double v = b / 1024.0; int i = 0;
        while (v >= 1024 && i < u.Length - 1) { v /= 1024; i++; }
        return v < 10 ? $"{v:0.0} {u[i]}" : $"{v:0} {u[i]}";
    }

    public static string Date(DateTime? d)
    {
        if (d is not DateTime t) return "";
        return t.Date == DateTime.Today ? $"Today {t:HH:mm}" : t.ToString("yyyy-MM-dd");
    }

    public static string JoinRel(string a, string b) => a.Length == 0 ? b : b.Length == 0 ? a : $"{a}/{b}";
}
