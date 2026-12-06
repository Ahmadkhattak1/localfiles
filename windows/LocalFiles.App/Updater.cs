using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Windows;

namespace LocalFiles.App;

/// Quiet updates from GitHub Releases. Checks once a little after launch and then once a day while the app
/// keeps running. Never shows a dialog and never complains when offline: when a newer version exists, the
/// window just shows a small "Update" button. One click downloads the installer, runs it silently and
/// restarts LocalFiles. A portable copy (no installer) gets a link to the release page instead.
public static class Updater
{
    public const string Repo = "Ahmadkhattak1/localfiles";
    public static string ReleasePage { get; private set; } = $"https://github.com/{Repo}/releases/latest";

    public enum Phase { Idle, Available, Downloading, Installing, Failed }
    public static Phase State { get; private set; } = Phase.Idle;
    public static string? Latest { get; private set; }
    public static double Progress { get; private set; }
    public static event Action? Changed;

    /// LOCALFILES_PRETEND_VERSION lets a test build act as an older version, to try the update flow.
    public static Version Current { get; } =
        TryParse(Environment.GetEnvironmentVariable("LOCALFILES_PRETEND_VERSION") ?? "", out var pretend) && pretend.Major + pretend.Minor + pretend.Build > 0
            ? pretend : Trim(typeof(Updater).Assembly.GetName().Version);
    /// Installed with the Setup (the uninstaller sits next to the exe), as opposed to the portable zip.
    public static bool Installed => File.Exists(Path.Combine(AppContext.BaseDirectory, "unins000.exe"));

    static readonly HttpClient Http = MakeClient();
    static Timer? _timer;
    static string? _setupUrl, _setupDigest;
    static long _setupSize;

    static HttpClient MakeClient()
    {
        var c = new HttpClient { Timeout = TimeSpan.FromMinutes(15) };
        c.DefaultRequestHeaders.UserAgent.ParseAdd($"LocalFiles/{Current}");
        return c;
    }

    public static void Start() =>
        _timer ??= new Timer(_ => _ = CheckAsync(), null, TimeSpan.FromSeconds(20), TimeSpan.FromHours(24));

    static async Task CheckAsync()
    {
        if (State is Phase.Downloading or Phase.Installing) return;
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, $"https://api.github.com/repos/{Repo}/releases/latest");
            req.Headers.Accept.ParseAdd("application/vnd.github+json");
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));
            using var res = await Http.SendAsync(req, cts.Token);
            if (!res.IsSuccessStatusCode) return;
            using var doc = JsonDocument.Parse(await res.Content.ReadAsStringAsync(cts.Token));
            var root = doc.RootElement;
            var tag = root.GetProperty("tag_name").GetString() ?? "";
            if (!TryParse(tag, out var latest) || latest <= Current) return;
            if (root.TryGetProperty("html_url", out var page) && page.GetString() is { } p) ReleasePage = p;
            _setupUrl = null;
            foreach (var a in root.GetProperty("assets").EnumerateArray())
            {
                var name = a.GetProperty("name").GetString() ?? "";
                if (!name.StartsWith("LocalFiles-Setup-", StringComparison.OrdinalIgnoreCase) || !name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) continue;
                _setupUrl = a.GetProperty("browser_download_url").GetString();
                _setupSize = a.GetProperty("size").GetInt64();
                _setupDigest = a.TryGetProperty("digest", out var d) && d.ValueKind == JsonValueKind.String ? d.GetString() : null;
            }
            Latest = latest.ToString();
            Log.Write($"Update available: {Latest} (running {Current})");
            Set(Phase.Available);
        }
        catch (Exception ex) { Log.Write($"Update check skipped: {ex.Message}"); }
    }

    /// The button's action: install in place, or open the release page for portable copies.
    public static async Task UpdateNowAsync()
    {
        if (State is Phase.Downloading or Phase.Installing) return;
        if (!Installed || _setupUrl == null) { Open(ReleasePage); return; }
        try
        {
            Progress = 0;
            Set(Phase.Downloading);
            var dir = Path.Combine(Path.GetTempPath(), "LocalFiles-update");
            Directory.CreateDirectory(dir);
            var file = Path.Combine(dir, $"LocalFiles-Setup-{Latest}.exe");
            using (var res = await Http.GetAsync(_setupUrl, HttpCompletionOption.ResponseHeadersRead))
            {
                res.EnsureSuccessStatusCode();
                await using var src = await res.Content.ReadAsStreamAsync();
                await using var dst = File.Create(file);
                var buf = new byte[81920];
                long done = 0;
                int n;
                while ((n = await src.ReadAsync(buf)) > 0)
                {
                    await dst.WriteAsync(buf.AsMemory(0, n));
                    done += n;
                    var p = _setupSize > 0 ? (double)done / _setupSize : 0;
                    if (p - Progress >= 0.01) { Progress = p; Set(Phase.Downloading); }
                }
            }
            if (_setupSize > 0 && new FileInfo(file).Length != _setupSize) throw new IOException("The download was incomplete.");
            if (_setupDigest is { } dg && dg.StartsWith("sha256:", StringComparison.OrdinalIgnoreCase))
            {
                await using var fs = File.OpenRead(file);
                var hash = Convert.ToHexString(await SHA256.HashDataAsync(fs));
                if (!hash.Equals(dg[7..], StringComparison.OrdinalIgnoreCase)) throw new IOException("The download didn't match the release.");
            }
            Set(Phase.Installing);
            Log.Write($"Installing {Latest} from {file}");
            // Run the installer silently, then start the new version. cmd waits for Setup to finish; Setup closes
            // this app if it's still running.
            var exe = Environment.ProcessPath ?? Path.Combine(AppContext.BaseDirectory, "LocalFiles.exe");
            Process.Start(new ProcessStartInfo("cmd.exe",
                $"/c \"\"{file}\" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS & start \"\" \"{exe}\"\"")
            { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.GetTempPath() });
            Application.Current.Dispatcher.Invoke(() => ((App)Application.Current).Quit());
        }
        catch (Exception ex)
        {
            Log.Write($"Update failed: {ex}");
            Set(Phase.Failed);
        }
    }

    public static void Open(string url)
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); } catch { }
    }

    static void Set(Phase p)
    {
        State = p;
        try { Changed?.Invoke(); } catch { }
    }

    public static bool TryParse(string tag, out Version v)
    {
        var s = tag.Trim().TrimStart('v', 'V');
        var dash = s.IndexOfAny(['-', '+']);
        if (dash >= 0) s = s[..dash];
        if (Version.TryParse(s.Contains('.') ? s : s + ".0", out var parsed)) { v = Trim(parsed); return true; }
        v = new Version(0, 0, 0);
        return false;
    }

    static Version Trim(Version? v) => v == null ? new Version(0, 0, 0) : new Version(v.Major, Math.Max(v.Minor, 0), Math.Max(v.Build, 0));
}
