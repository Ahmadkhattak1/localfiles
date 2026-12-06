using System.Collections.Concurrent;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;

namespace LocalFiles.Core;

public sealed record SharedRoot(string Id, string Name, string Path, bool ReadOnly = false);

/// A device that signed in with the PIN and asked to be remembered (docs/PROTOCOL.md section 5).
public sealed class TrustedDevice
{
    public string ClientId { get; set; } = "";
    public string ClientName { get; set; } = "";
    public string DeviceKey { get; set; } = "";
    public DateTime AddedAt { get; set; } = DateTime.UtcNow;
    public DateTime LastSeen { get; set; } = DateTime.UtcNow;
}

/// Thrown by handlers to send an error status to the client.
public sealed class HttpError(int status, string message, object? extra = null) : Exception(message)
{
    public int Status { get; } = status;
    public object? Extra { get; } = extra;
}

public sealed record ActiveClient(string ClientId, string Name, string Address);

/// Serves this device's shared folders to other LocalFiles devices over TLS.
public sealed class FileServer : IDisposable
{
    sealed class Session(string clientName, string address, string clientId, bool viaDevice)
    {
        public string ClientName { get; } = clientName;
        public string Address { get; } = address;
        public string ClientId { get; } = clientId;
        public bool ViaDevice { get; } = viaDevice;
        public DateTime LastSeen { get; set; } = DateTime.UtcNow;
    }

    sealed class UploadSession
    {
        public required string Id, RootId, Dir, Name, TempPath;
        public required long Size;
        public long? MTime;
        public bool Overwrite;
        public long Offset;
        public DateTime Touched = DateTime.UtcNow;
        public readonly SemaphoreSlim Lock = new(1, 1);
    }

    public const long SmallUploadLimit = 8L << 20, MaxChunk = 64L << 20;
    const int ManifestLimit = 100_000;

    readonly ConcurrentDictionary<string, DateTime> _nonces = new();
    readonly ConcurrentDictionary<string, Session> _sessions = new();
    readonly ConcurrentDictionary<string, int> _failures = new();
    readonly ConcurrentDictionary<string, DateTime> _lockedUntil = new();
    readonly ConcurrentDictionary<string, UploadSession> _uploads = new();
    readonly object _trustLock = new();
    List<TrustedDevice> _trusted = [];
    readonly X509Certificate2 _cert;
    TcpListener? _listener;
    CancellationTokenSource? _cts;
    string _pin;

    public string DeviceId { get; }
    public string DeviceName { get; set; }
    public string Platform { get; }
    public string Fingerprint { get; }
    public IReadOnlyList<SharedRoot> Roots { get; set; }
    public int Port { get; private set; }
    public bool Running => _listener != null;

    /// Clipboard sharing (section 11). Read returns null when the clipboard can't be read right now.
    public bool ClipboardEnabled { get; set; }
    public Func<string?>? ClipboardRead { get; set; }
    public Func<string, bool>? ClipboardWrite { get; set; }
    /// Makes a JPEG thumbnail for a file, or returns null (section 10).
    public Func<string, int, byte[]?>? Thumbnailer { get; set; }
    /// Moves a file or folder to the recycle bin; returns false to fall back to deleting.
    public Func<string, bool>? Recycle { get; set; }
    public string UploadTempDir { get; set; } = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "LocalFiles-uploads");

    /// Raised (on a background thread) for things the host may want to show.
    public event Action<string>? Activity;
    /// Raised (on a background thread) when the trusted-device list changes; save TrustedDevices.
    public event Action? TrustedChanged;

    public FileServer(string deviceId, string deviceName, string platform, string pin, IReadOnlyList<SharedRoot> roots, X509Certificate2 cert)
    {
        DeviceId = deviceId; DeviceName = deviceName; Platform = platform; _pin = pin; Roots = roots; _cert = cert;
        Fingerprint = Identity.Fingerprint(cert);
    }

    public string Pin
    {
        get => _pin;
        set
        {
            if (value == _pin) return;
            _pin = value;
            foreach (var kv in _sessions.Where(kv => !kv.Value.ViaDevice).ToList()) _sessions.TryRemove(kv.Key, out _);
        }
    }

    public IReadOnlyList<TrustedDevice> TrustedDevices
    {
        get { lock (_trustLock) return _trusted.ToList(); }
        set { lock (_trustLock) _trusted = value.ToList(); }
    }

    public void RemoveTrusted(string clientId)
    {
        lock (_trustLock) _trusted.RemoveAll(t => t.ClientId == clientId);
        foreach (var kv in _sessions.Where(kv => kv.Value.ViaDevice && kv.Value.ClientId == clientId).ToList()) _sessions.TryRemove(kv.Key, out _);
        RaiseTrusted();
    }

    public void RemoveAllTrusted()
    {
        lock (_trustLock) _trusted.Clear();
        foreach (var kv in _sessions.Where(kv => kv.Value.ViaDevice).ToList()) _sessions.TryRemove(kv.Key, out _);
        RaiseTrusted();
    }

    void RaiseTrusted() { try { TrustedChanged?.Invoke(); } catch { } }

    /// Devices that made a signed-in request recently (connected apps check in every ~15 s).
    public IReadOnlyList<ActiveClient> ActiveClients(TimeSpan? within = null)
    {
        var since = DateTime.UtcNow - (within ?? TimeSpan.FromSeconds(45));
        return _sessions.Values.Where(s => s.LastSeen >= since)
            .GroupBy(s => s.ClientId.Length > 0 ? s.ClientId : s.ClientName + "@" + s.Address)
            .Select(g => { var s = g.OrderByDescending(x => x.LastSeen).First(); return new ActiveClient(s.ClientId, s.ClientName, s.Address); })
            .ToList();
    }

    public IReadOnlyList<string> ConnectedClients => ActiveClients().Select(c => $"{c.Name} ({c.Address})").ToList();

    public int Start(int port = Protocol.DefaultPort)
    {
        if (_listener != null) return Port;
        TcpListener l;
        try { l = new TcpListener(IPAddress.Any, port); l.Start(); }
        catch (SocketException) { l = new TcpListener(IPAddress.Any, 0); l.Start(); }
        _listener = l;
        Port = ((IPEndPoint)l.LocalEndpoint).Port;
        _cts = new CancellationTokenSource();
        _ = AcceptLoop(l, _cts.Token);
        return Port;
    }

    public void Stop()
    {
        _cts?.Cancel();
        try { _listener?.Stop(); } catch { }
        _listener = null;
        _sessions.Clear();
    }

    public void Dispose() => Stop();

    async Task AcceptLoop(TcpListener l, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            TcpClient c;
            try { c = await l.AcceptTcpClientAsync(ct); }
            catch (OperationCanceledException) { break; }
            catch (ObjectDisposedException) { break; }
            catch { continue; }
            _ = Task.Run(() => HandleConnection(c, ct), ct);
        }
    }

    async Task HandleConnection(TcpClient client, CancellationToken ct)
    {
        using var _ = client;
        client.NoDelay = true;
        var remote = (client.Client.RemoteEndPoint as IPEndPoint)?.Address ?? IPAddress.None;
        if (remote.IsIPv4MappedToIPv6) remote = remote.MapToIPv4();
        try
        {
            await using var tls = new SslStream(client.GetStream(), false);
            using (var hs = CancellationTokenSource.CreateLinkedTokenSource(ct))
            {
                hs.CancelAfter(TimeSpan.FromSeconds(10));
                await tls.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
                {
                    ServerCertificate = _cert,
                    EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
                    ClientCertificateRequired = false,
                }, hs.Token);
            }
            var stream = new ReadBufferedStream(tls);
            while (!ct.IsCancellationRequested)
            {
                HttpRequest? req;
                using (var idle = CancellationTokenSource.CreateLinkedTokenSource(ct))
                {
                    idle.CancelAfter(TimeSpan.FromSeconds(30));
                    req = await HttpRequest.ReadAsync(stream, remote, idle.Token);
                }
                if (req == null) return;
                bool ok = await Handle(req, stream, ct);
                await stream.FlushAsync(ct);
                await ((LimitedStream)req.Body).DrainAsync(ct);
                if (!ok || !req.KeepAlive) return;
            }
        }
        catch { /* handshake failed or connection dropped */ }
    }

    string[] Features
    {
        get
        {
            var f = new List<string> { "resume", "manifest", "delete", "clipboard" };
            if (Thumbnailer != null) f.Add("thumb");
            return f.ToArray();
        }
    }

    /// Returns false if the connection must be closed (e.g. a failed streaming response).
    async Task<bool> Handle(HttpRequest req, Stream s, CancellationToken ct)
    {
        try
        {
            switch (req.Method, req.Path)
            {
                case ("GET", "/api/info"):
                    await Json(s, req, new { app = Protocol.AppId, protocol = Protocol.Version, id = DeviceId, name = DeviceName, platform = Platform, fingerprint = Fingerprint, features = Features });
                    return true;
                case ("GET", "/api/challenge"):
                    await Challenge(s, req);
                    return true;
                case ("POST", "/api/auth"):
                    await Auth(s, req, ct);
                    return true;
                case ("POST", "/api/auth/device"):
                    await AuthDevice(s, req, ct);
                    return true;
            }
            var session = Authorize(req);
            switch (req.Method, req.Path)
            {
                case ("GET", "/api/roots"):
                    await Json(s, req, new { roots = Roots.Select(r => new { id = r.Id, name = r.Name, readOnly = r.ReadOnly }), clipboard = ClipboardEnabled });
                    return true;
                case ("GET", "/api/list"):
                    await List(s, req);
                    return true;
                case ("GET", "/api/search"):
                    await Search(s, req, ct);
                    return true;
                case ("GET", "/api/manifest"):
                    await Manifest(s, req, ct);
                    return true;
                case ("GET", "/api/file"):
                case ("HEAD", "/api/file"):
                    return await Download(s, req, session, ct);
                case ("GET", "/api/thumb"):
                    await Thumb(s, req, ct);
                    return true;
                case ("PUT", "/api/upload"):
                    await Upload(s, req, session, ct);
                    return true;
                case ("POST", "/api/upload/start"):
                    await UploadStart(s, req, ct);
                    return true;
                case ("PUT", "/api/upload/chunk"):
                    await UploadChunk(s, req, session, ct);
                    return true;
                case ("GET", "/api/upload/status"):
                    {
                        var u = _uploads.TryGetValue(req.Q("id"), out var x) ? x : throw new HttpError(404, "Upload not found");
                        await Json(s, req, new { offset = u.Offset, size = u.Size });
                        return true;
                    }
                case ("POST", "/api/mkdir"):
                    await Mkdir(s, req);
                    return true;
                case ("POST", "/api/delete"):
                    await Delete(s, req, session);
                    return true;
                case ("GET", "/api/clipboard"):
                    await ClipboardGet(s, req);
                    return true;
                case ("POST", "/api/clipboard"):
                    await ClipboardSet(s, req, session, ct);
                    return true;
                case ("POST", "/api/logout"):
                    foreach (var kv in _sessions.Where(kv => kv.Value == session).ToList()) _sessions.TryRemove(kv.Key, out var _r);
                    await Json(s, req, new { ok = true });
                    return true;
            }
            throw new HttpError(404, "Not found");
        }
        catch (HttpError e)
        {
            if (e.Extra != null) await Json(s, req, e.Extra, e.Status);
            else await Error(s, req, e.Status, e.Message);
        }
        catch (UnauthorizedAccessException)
        {
            await Error(s, req, 403, "Permission denied");
        }
        catch (FileNotFoundException) { await Error(s, req, 404, "Not found"); }
        catch (DirectoryNotFoundException) { await Error(s, req, 404, "Not found"); }
        catch (JsonException) { await Error(s, req, 400, "Bad JSON"); }
        catch (IOException e) when (e is not EndOfStreamException)
        {
            await Error(s, req, 500, e.Message);
        }
        return true;
    }

    static Task Json(Stream s, HttpRequest req, object body, int status = 200) =>
        HttpResponse.WriteJsonAsync(s, status, JsonSerializer.Serialize(body), req.KeepAlive);

    static Task Error(Stream s, HttpRequest req, int status, string message) => Json(s, req, new { error = message }, status);

    void Log(string m) { try { Activity?.Invoke(m); } catch { } }

    // ---- auth ---------------------------------------------------------------

    static string RandomToken(int bytes) =>
        Convert.ToBase64String(RandomNumberGenerator.GetBytes(bytes)).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    static string Hmac(string key, string msg)
    {
        using var h = new HMACSHA256(Encoding.UTF8.GetBytes(key));
        return Convert.ToHexString(h.ComputeHash(Encoding.UTF8.GetBytes(msg))).ToLowerInvariant();
    }

    public static string PinProof(string pin, string nonce, string serverFingerprint) => Hmac(pin, $"lf2|{nonce}|{serverFingerprint}");
    public static string DeviceProof(string deviceKey, string nonce, string serverFingerprint) => Hmac(deviceKey, $"lf2-device|{nonce}|{serverFingerprint}");

    static bool SameText(string a, string b) =>
        CryptographicOperations.FixedTimeEquals(Encoding.ASCII.GetBytes(a), Encoding.ASCII.GetBytes(b));

    Task Challenge(Stream s, HttpRequest req)
    {
        var now = DateTime.UtcNow;
        foreach (var kv in _nonces.Where(kv => now - kv.Value > TimeSpan.FromMinutes(2)).ToList()) _nonces.TryRemove(kv.Key, out var _r);
        if (_nonces.Count > 10_000) throw new HttpError(429, "Busy");
        var nonce = RandomToken(16);
        _nonces[nonce] = now;
        return Json(s, req, new { nonce });
    }

    static async Task<JsonElement> ReadJson(HttpRequest req, CancellationToken ct, int max = 64 * 1024)
    {
        if (req.ContentLength > max) throw new HttpError(413, "Too large");
        using var doc = await JsonDocument.ParseAsync(req.Body, cancellationToken: ct);
        if (doc.RootElement.ValueKind != JsonValueKind.Object) throw new HttpError(400, "Bad JSON");
        return doc.RootElement.Clone();
    }

    static string Str(JsonElement j, string k) => j.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
    static bool Bool(JsonElement j, string k) => j.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.True;
    static long? Long(JsonElement j, string k) => j.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out var n) ? n : null;

    void CheckLockout(string ip)
    {
        if (_lockedUntil.TryGetValue(ip, out var until) && DateTime.UtcNow < until)
            throw new HttpError(429, $"Too many wrong PINs. Try again in {(int)(until - DateTime.UtcNow).TotalSeconds + 1} s.");
    }

    void Fail(string ip)
    {
        int n = _failures.AddOrUpdate(ip, 1, (_, v) => v + 1);
        if (n >= 5) _lockedUntil[ip] = DateTime.UtcNow.AddSeconds(Math.Min(3600, 30 * Math.Pow(2, n - 5)));
    }

    async Task Auth(Stream s, HttpRequest req, CancellationToken ct)
    {
        var ip = req.RemoteAddress.ToString();
        CheckLockout(ip);
        var j = await ReadJson(req, ct);
        var nonce = Str(j, "nonce"); var proof = Str(j, "proof");
        var clientName = Str(j, "clientName").Trim(); var clientId = Str(j, "clientId").Trim();
        if (clientName.Length > 100) clientName = clientName[..100];
        if (!_nonces.TryRemove(nonce, out var _n)) throw new HttpError(400, "Challenge expired, try again");
        if (!SameText(proof, PinProof(_pin, nonce, Fingerprint)))
        {
            Fail(ip);
            Log($"Wrong PIN from {(clientName.Length > 0 ? clientName : ip)}");
            throw new HttpError(401, "Wrong PIN");
        }
        _failures.TryRemove(ip, out var _f);
        var name = clientName.Length > 0 ? clientName : ip;
        string? deviceKey = null;
        if (Bool(j, "remember") && clientId.Length > 0)
        {
            deviceKey = Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();
            lock (_trustLock)
            {
                _trusted.RemoveAll(t => t.ClientId == clientId);
                _trusted.Add(new TrustedDevice { ClientId = clientId, ClientName = name, DeviceKey = deviceKey });
            }
            RaiseTrusted();
        }
        var token = RandomToken(32);
        _sessions[token] = new Session(name, ip, clientId, deviceKey != null);
        Log($"{name} connected");
        await Json(s, req, deviceKey != null ? new { token, deviceKey } : new { token, deviceKey = (string?)null });
    }

    async Task AuthDevice(Stream s, HttpRequest req, CancellationToken ct)
    {
        var ip = req.RemoteAddress.ToString();
        CheckLockout(ip);
        var j = await ReadJson(req, ct);
        var nonce = Str(j, "nonce"); var proof = Str(j, "proof"); var clientId = Str(j, "clientId");
        if (!_nonces.TryRemove(nonce, out var _n)) throw new HttpError(400, "Challenge expired, try again");
        TrustedDevice? t;
        lock (_trustLock) t = _trusted.FirstOrDefault(x => x.ClientId == clientId);
        if (t == null || !SameText(proof, DeviceProof(t.DeviceKey, nonce, Fingerprint)))
        {
            Fail(ip);
            throw new HttpError(401, "This device is not trusted any more. Enter the PIN.");
        }
        _failures.TryRemove(ip, out var _f);
        t.LastSeen = DateTime.UtcNow;
        RaiseTrusted();
        var token = RandomToken(32);
        _sessions[token] = new Session(t.ClientName, ip, clientId, true);
        Log($"{t.ClientName} connected");
        await Json(s, req, new { token });
    }

    Session Authorize(HttpRequest req)
    {
        string? token = null;
        if (req.Headers.TryGetValue("Authorization", out var a) && a.StartsWith("Bearer ")) token = a[7..];
        else if (req.Query.TryGetValue("t", out var t)) token = t;
        if (token == null || !_sessions.TryGetValue(token, out var s)) throw new HttpError(401, "PIN required");
        s.LastSeen = DateTime.UtcNow;
        return s;
    }

    // ---- path safety --------------------------------------------------------

    SharedRoot Root(HttpRequest req) =>
        Roots.FirstOrDefault(r => r.Id == req.Q("root")) ?? throw new HttpError(404, "Shared folder not found");

    static readonly char[] Seps = ['/', '\\'];

    /// Maps a client relative path to an absolute path inside the root, refusing escapes.
    public static string Resolve(SharedRoot root, string rel, bool mustExist = true)
    {
        var parts = rel.Split(Seps, StringSplitOptions.RemoveEmptyEntries);
        foreach (var p in parts)
            if (p == "." || p == ".." || p.Contains('\0') || p.Contains(':')) throw new HttpError(400, "Invalid path");
        var abs = parts.Length == 0 ? root.Path : System.IO.Path.Combine([root.Path, .. parts]);
        var rootReal = RealPath(root.Path);
        var probe = abs;
        while (!Directory.Exists(probe) && !File.Exists(probe))
        {
            if (mustExist) throw new HttpError(404, "Not found");
            var parent = System.IO.Path.GetDirectoryName(probe);
            if (parent == null || parent == probe) break;
            probe = parent;
        }
        var real = RealPath(probe);
        if (!IsWithin(rootReal, real)) throw new HttpError(403, "Outside shared folder");
        return abs;
    }

    static string RealPath(string path)
    {
        // Resolve symlinks/junctions component by component.
        var full = System.IO.Path.GetFullPath(path);
        var root = System.IO.Path.GetPathRoot(full)!;
        var current = root;
        foreach (var part in full[root.Length..].Split(System.IO.Path.DirectorySeparatorChar, StringSplitOptions.RemoveEmptyEntries))
        {
            current = System.IO.Path.Combine(current, part);
            try
            {
                FileSystemInfo info = Directory.Exists(current) ? new DirectoryInfo(current) : new FileInfo(current);
                if (info.LinkTarget != null)
                {
                    var target = info.ResolveLinkTarget(true);
                    if (target != null) current = target.FullName;
                }
            }
            catch { }
        }
        return System.IO.Path.TrimEndingDirectorySeparator(current);
    }

    static bool IsWithin(string root, string path)
    {
        var cmp = OperatingSystem.IsWindows() || OperatingSystem.IsMacOS() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        root = System.IO.Path.TrimEndingDirectorySeparator(root);
        path = System.IO.Path.TrimEndingDirectorySeparator(path);
        if (string.Equals(root, path, cmp)) return true;
        var prefix = root.EndsWith(System.IO.Path.DirectorySeparatorChar) ? root : root + System.IO.Path.DirectorySeparatorChar;
        return path.StartsWith(prefix, cmp);
    }

    static string RelOf(SharedRoot root, string abs)
    {
        var r = System.IO.Path.GetRelativePath(root.Path, abs);
        return r == "." ? "" : r.Replace('\\', '/');
    }

    static RemoteEntry? Entry(SharedRoot root, FileSystemInfo i)
    {
        try
        {
            bool dir = i is DirectoryInfo;
            if (!dir && !i.Exists) return null;
            return new RemoteEntry
            {
                Name = i.Name,
                Path = RelOf(root, i.FullName),
                IsDir = dir,
                Size = dir ? 0 : ((FileInfo)i).Length,
                MTime = new DateTimeOffset(i.LastWriteTimeUtc).ToUnixTimeMilliseconds(),
            };
        }
        catch { return null; }
    }

    // ---- operations ---------------------------------------------------------

    static readonly EnumerationOptions ListOpts = new() { IgnoreInaccessible = true, AttributesToSkip = 0, RecurseSubdirectories = false };

    Task List(Stream s, HttpRequest req)
    {
        var root = Root(req);
        var abs = Resolve(root, req.Q("path"));
        var dir = new DirectoryInfo(abs);
        if (!dir.Exists) throw new HttpError(404, "Not a folder");
        var entries = dir.EnumerateFileSystemInfos("*", ListOpts).Select(i => Entry(root, i)).Where(e => e != null).ToList();
        return Json(s, req, new { entries });
    }

    static readonly HashSet<string> SkipDirs = new(StringComparer.OrdinalIgnoreCase) { "node_modules", "$RECYCLE.BIN", "System Volume Information" };

    Task Search(Stream s, HttpRequest req, CancellationToken ct)
    {
        var root = Root(req);
        var start = Resolve(root, req.Q("path"));
        var term = req.Q("q").Trim();
        if (term.Length == 0) throw new HttpError(400, "Empty search");
        int limit = int.TryParse(req.Q("limit"), out var l) ? l : 300;
        var deadline = DateTime.UtcNow.AddSeconds(10);
        var results = new List<RemoteEntry>();
        var queue = new Queue<string>();
        queue.Enqueue(start);
        bool truncated = false;
        while (queue.Count > 0 && !truncated)
        {
            var dir = queue.Dequeue();
            IEnumerable<FileSystemInfo> items;
            try { items = new DirectoryInfo(dir).EnumerateFileSystemInfos("*", ListOpts); } catch { continue; }
            try
            {
                foreach (var i in items)
                {
                    if (i.Name.Contains(term, StringComparison.OrdinalIgnoreCase) && Entry(root, i) is RemoteEntry e) results.Add(e);
                    if (i is DirectoryInfo d && !d.Name.StartsWith('.') && !SkipDirs.Contains(d.Name) && d.LinkTarget == null)
                        queue.Enqueue(d.FullName);
                    if (results.Count >= limit || DateTime.UtcNow > deadline || ct.IsCancellationRequested) { truncated = true; break; }
                }
            }
            catch { }
        }
        return Json(s, req, new { results, truncated });
    }

    static void CheckWritable(SharedRoot root)
    {
        if (root.ReadOnly) throw new HttpError(403, "This folder is read-only");
    }

    static bool SkipInManifest(FileSystemInfo i) =>
        i.Name.StartsWith('.') || i.Name.EndsWith(".lfpart", StringComparison.OrdinalIgnoreCase) ||
        (i is DirectoryInfo && (SkipDirs.Contains(i.Name) || i.LinkTarget != null));

    Task Manifest(Stream s, HttpRequest req, CancellationToken ct)
    {
        var root = Root(req);
        var start = Resolve(root, req.Q("path"));
        if (!Directory.Exists(start)) throw new HttpError(404, "Not a folder");
        var entries = new List<RemoteEntry>();
        var queue = new Queue<string>([start]);
        bool truncated = false;
        while (queue.Count > 0 && !truncated && !ct.IsCancellationRequested)
        {
            IEnumerable<FileSystemInfo> items;
            try { items = new DirectoryInfo(queue.Dequeue()).EnumerateFileSystemInfos("*", ListOpts); } catch { continue; }
            try
            {
                foreach (var i in items)
                {
                    if (SkipInManifest(i)) continue;
                    if (Entry(root, i) is not RemoteEntry e) continue;
                    entries.Add(e);
                    if (i is DirectoryInfo d) queue.Enqueue(d.FullName);
                    if (entries.Count >= ManifestLimit) { truncated = true; break; }
                }
            }
            catch { }
        }
        return Json(s, req, new { entries, truncated });
    }

    public static string ETag(FileInfo f) => $"\"{f.Length}-{new DateTimeOffset(f.LastWriteTimeUtc).ToUnixTimeMilliseconds()}\"";

    /// Parses a single "bytes=a-b" range. Returns null for no/ignored range.
    static (long start, long end)? ParseRange(string? header, long size)
    {
        if (string.IsNullOrEmpty(header) || !header.StartsWith("bytes=")) return null;
        var spec = header[6..].Trim();
        if (spec.Contains(',')) return null;
        int dash = spec.IndexOf('-');
        if (dash < 0) return null;
        var a = spec[..dash].Trim(); var b = spec[(dash + 1)..].Trim();
        long start, end;
        if (a.Length == 0)
        {
            if (!long.TryParse(b, out var suffix) || suffix <= 0) return null;
            start = Math.Max(0, size - suffix); end = size - 1;
        }
        else
        {
            if (!long.TryParse(a, out start) || start < 0) return null;
            end = b.Length == 0 ? size - 1 : long.TryParse(b, out var e) ? Math.Min(e, size - 1) : -1;
            if (b.Length > 0 && end < 0) return null;
        }
        if (start >= size || end < start) throw new HttpError(416, "Range not satisfiable", new { error = "Range not satisfiable", size });
        return (start, end);
    }

    async Task<bool> Download(Stream s, HttpRequest req, Session session, CancellationToken ct)
    {
        var root = Root(req);
        var abs = Resolve(root, req.Q("path"));
        var info = new FileInfo(abs);
        if (!info.Exists) throw new HttpError(404, "Not a file");
        await using var f = new FileStream(abs, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16, true);
        long size = f.Length;
        var etag = ETag(info);
        (long start, long end)? range = null;
        bool ifRangeOk = !req.Headers.TryGetValue("If-Range", out var ir) || ir == etag;
        if (ifRangeOk)
        {
            try { range = ParseRange(req.Headers.GetValueOrDefault("Range"), size); }
            catch (HttpError e) when (e.Status == 416)
            {
                await HttpResponse.WriteHeadAsync(s, 416, "application/json", 0, [new("Content-Range", $"bytes */{size}")], req.KeepAlive, ct);
                return true;
            }
        }
        var name = System.IO.Path.GetFileName(abs);
        var headers = new List<KeyValuePair<string, string>>
        {
            new("Content-Disposition", $"attachment; filename*=UTF-8''{Uri.EscapeDataString(name)}"),
            new("Accept-Ranges", "bytes"),
            new("ETag", etag),
            new("Last-Modified", info.LastWriteTimeUtc.ToString("r")),
        };
        long from = 0, count = size;
        int status = 200;
        if (range is { } r)
        {
            status = 206; from = r.start; count = r.end - r.start + 1;
            headers.Add(new("Content-Range", $"bytes {r.start}-{r.end}/{size}"));
        }
        await HttpResponse.WriteHeadAsync(s, status, MimeTypes.For(name), count, headers, req.KeepAlive, ct);
        if (req.Method == "HEAD") return true;
        if (from == 0 && status == 200) Log($"{session.ClientName} is downloading {name}");
        try
        {
            f.Seek(from, SeekOrigin.Begin);
            var buf = new byte[1 << 16];
            long left = count;
            while (left > 0)
            {
                int n = await f.ReadAsync(buf.AsMemory(0, (int)Math.Min(buf.Length, left)), ct);
                if (n == 0) return false; // file shrank: we promised more bytes, so drop the connection
                await s.WriteAsync(buf.AsMemory(0, n), ct);
                left -= n;
            }
            await s.FlushAsync(ct);
            return true;
        }
        catch { return false; } // headers already sent: just drop the connection
    }

    async Task Thumb(Stream s, HttpRequest req, CancellationToken ct)
    {
        var root = Root(req);
        var abs = Resolve(root, req.Q("path"));
        if (!File.Exists(abs)) throw new HttpError(404, "Not a file");
        int size = int.TryParse(req.Q("size"), out var z) ? Math.Clamp(z, 16, 1024) : 256;
        byte[]? jpeg = null;
        try { if (Thumbnailer != null) jpeg = await Task.Run(() => Thumbnailer(abs, size), ct); } catch { }
        if (jpeg == null) throw new HttpError(415, "No preview for this file");
        await HttpResponse.WriteHeadAsync(s, 200, "image/jpeg", jpeg.Length, null, req.KeepAlive, ct);
        await s.WriteAsync(jpeg, ct);
    }

    static void CheckName(string name)
    {
        if (name.Length == 0 || name == "." || name == ".." || name.IndexOfAny(['/', '\\', '\0', ':']) >= 0)
            throw new HttpError(400, "Invalid name");
    }

    async Task Upload(Stream s, HttpRequest req, Session session, CancellationToken ct)
    {
        var root = Root(req);
        CheckWritable(root);
        var name = req.Q("name").Trim();
        CheckName(name);
        var dirAbs = Resolve(root, req.Q("path"));
        if (!Directory.Exists(dirAbs)) throw new HttpError(404, "Folder not found");
        Directory.CreateDirectory(UploadTempDir);
        var part = System.IO.Path.Combine(UploadTempDir, RandomToken(12) + ".lfpart");
        string target;
        try
        {
            await using (var f = new FileStream(part, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16, true))
                await req.Body.CopyToAsync(f, 1 << 16, ct);
            if (req.ContentLength >= 0 && new FileInfo(part).Length != req.ContentLength) throw new HttpError(400, "Upload incomplete");
            target = MoveIntoPlace(part, dirAbs, name, false);
        }
        catch
        {
            try { File.Delete(part); } catch { }
            throw;
        }
        Log($"{session.ClientName} sent you {System.IO.Path.GetFileName(target)}");
        await Json(s, req, new { name = System.IO.Path.GetFileName(target), path = RelOf(root, target) });
    }

    static readonly object MoveLock = new();

    static string MoveIntoPlace(string temp, string dir, string name, bool overwrite)
    {
        lock (MoveLock)
        {
            var target = overwrite ? System.IO.Path.Combine(dir, name) : FreeName(dir, name);
            if (Directory.Exists(target)) throw new HttpError(409, "A folder with that name exists");
            File.Move(temp, target, overwrite);
            return target;
        }
    }

    void ExpireUploads()
    {
        foreach (var u in _uploads.Values.Where(u => DateTime.UtcNow - u.Touched > TimeSpan.FromHours(24)).ToList())
            if (_uploads.TryRemove(u.Id, out _)) try { File.Delete(u.TempPath); } catch { }
    }

    async Task UploadStart(Stream s, HttpRequest req, CancellationToken ct)
    {
        ExpireUploads();
        var j = await ReadJson(req, ct);
        var root = Roots.FirstOrDefault(r => r.Id == Str(j, "root")) ?? throw new HttpError(404, "Shared folder not found");
        CheckWritable(root);
        var name = Str(j, "name").Trim();
        CheckName(name);
        var size = Long(j, "size") ?? -1;
        if (size < 0) throw new HttpError(400, "size is required");
        var dirAbs = Resolve(root, Str(j, "path"));
        if (!Directory.Exists(dirAbs)) throw new HttpError(404, "Folder not found");
        Directory.CreateDirectory(UploadTempDir);
        var id = RandomToken(18);
        var u = new UploadSession
        {
            Id = id, RootId = root.Id, Dir = dirAbs, Name = name, Size = size, MTime = Long(j, "mtime"),
            Overwrite = Bool(j, "overwrite"), TempPath = System.IO.Path.Combine(UploadTempDir, id + ".lfpart"),
        };
        File.WriteAllBytes(u.TempPath, []);
        _uploads[id] = u;
        if (size == 0)
        {
            var target = Finish(u);
            await Json(s, req, new { id, offset = 0, done = true, name = System.IO.Path.GetFileName(target), path = RelOf(root, target) });
            return;
        }
        await Json(s, req, new { id, offset = 0L });
    }

    string Finish(UploadSession u)
    {
        _uploads.TryRemove(u.Id, out _);
        var target = MoveIntoPlace(u.TempPath, u.Dir, u.Name, u.Overwrite);
        if (u.MTime is long ms) try { File.SetLastWriteTimeUtc(target, DateTimeOffset.FromUnixTimeMilliseconds(ms).UtcDateTime); } catch { }
        return target;
    }

    async Task UploadChunk(Stream s, HttpRequest req, Session session, CancellationToken ct)
    {
        if (!_uploads.TryGetValue(req.Q("id"), out var u)) throw new HttpError(404, "Upload not found");
        if (!long.TryParse(req.Q("offset"), out var offset)) throw new HttpError(400, "offset is required");
        if (req.ContentLength > MaxChunk) throw new HttpError(413, "Chunk too large");
        await u.Lock.WaitAsync(ct);
        try
        {
            if (offset != u.Offset) throw new HttpError(409, "Wrong offset", new { error = "Wrong offset", offset = u.Offset });
            if (u.Offset + req.ContentLength > u.Size) throw new HttpError(400, "More bytes than the file size");
            u.Touched = DateTime.UtcNow;
            try
            {
                await using var f = new FileStream(u.TempPath, FileMode.Open, FileAccess.Write, FileShare.None, 1 << 16, true);
                f.Seek(u.Offset, SeekOrigin.Begin);
                f.SetLength(u.Offset);
                var buf = new byte[1 << 16];
                int n;
                while ((n = await req.Body.ReadAsync(buf, ct)) > 0)
                {
                    await f.WriteAsync(buf.AsMemory(0, n), ct);
                    u.Offset += n;
                }
            }
            finally { u.Offset = new FileInfo(u.TempPath).Length; }
            if (u.Offset == u.Size)
            {
                var root = Roots.FirstOrDefault(r => r.Id == u.RootId) ?? throw new HttpError(404, "Shared folder not found");
                var target = Finish(u);
                Log($"{session.ClientName} sent you {System.IO.Path.GetFileName(target)}");
                await Json(s, req, new { offset = u.Offset, done = true, name = System.IO.Path.GetFileName(target), path = RelOf(root, target) });
                return;
            }
            await Json(s, req, new { offset = u.Offset, done = false });
        }
        finally { u.Lock.Release(); }
    }

    Task Mkdir(Stream s, HttpRequest req)
    {
        var root = Root(req);
        CheckWritable(root);
        var name = req.Q("name").Trim();
        CheckName(name);
        var dirAbs = Resolve(root, req.Q("path"));
        var target = System.IO.Path.Combine(dirAbs, name);
        if (Directory.Exists(target) || File.Exists(target)) throw new HttpError(409, "Already exists");
        Directory.CreateDirectory(target);
        return Json(s, req, new { path = RelOf(root, target) });
    }

    Task Delete(Stream s, HttpRequest req, Session session)
    {
        var root = Root(req);
        CheckWritable(root);
        var rel = req.Q("path").Trim('/');
        if (rel.Length == 0) throw new HttpError(400, "Can't delete the shared folder itself");
        var abs = Resolve(root, rel);
        if (string.Equals(System.IO.Path.TrimEndingDirectorySeparator(System.IO.Path.GetFullPath(abs)),
                          System.IO.Path.TrimEndingDirectorySeparator(System.IO.Path.GetFullPath(root.Path)), StringComparison.OrdinalIgnoreCase))
            throw new HttpError(400, "Can't delete the shared folder itself");
        bool recycled = false;
        try { recycled = Recycle?.Invoke(abs) ?? false; } catch { }
        if (!recycled)
        {
            if (Directory.Exists(abs)) Directory.Delete(abs, true);
            else if (File.Exists(abs)) File.Delete(abs);
            else throw new HttpError(404, "Not found");
        }
        Log($"{session.ClientName} deleted {System.IO.Path.GetFileName(abs)}");
        return Json(s, req, new { ok = true });
    }

    Task ClipboardGet(Stream s, HttpRequest req)
    {
        if (!ClipboardEnabled) throw new HttpError(403, "Clipboard sharing is off on this device");
        string? text = null;
        try { text = ClipboardRead?.Invoke(); } catch { }
        if (text == null) throw new HttpError(409, "The clipboard can't be read right now");
        return Json(s, req, new { text, updatedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() });
    }

    async Task ClipboardSet(Stream s, HttpRequest req, Session session, CancellationToken ct)
    {
        if (!ClipboardEnabled) throw new HttpError(403, "Clipboard sharing is off on this device");
        var j = await ReadJson(req, ct, 4 << 20);
        var text = Str(j, "text");
        if (Encoding.UTF8.GetByteCount(text) > 1 << 20) throw new HttpError(413, "Too large");
        bool ok = false;
        try { ok = ClipboardWrite?.Invoke(text) ?? false; } catch { }
        if (!ok) throw new HttpError(409, "The clipboard can't be changed right now");
        await Json(s, req, new { ok = true });
    }

    /// "a.txt", then "a (1).txt", "a (2).txt", ... whichever doesn't exist yet.
    public static string FreeName(string dir, string name)
    {
        var ext = System.IO.Path.GetExtension(name);
        var stem = System.IO.Path.GetFileNameWithoutExtension(name);
        var candidate = System.IO.Path.Combine(dir, name);
        for (int i = 1; File.Exists(candidate) || Directory.Exists(candidate); i++)
            candidate = System.IO.Path.Combine(dir, $"{stem} ({i}){ext}");
        return candidate;
    }
}

public static class MimeTypes
{
    static readonly Dictionary<string, string> Map = new(StringComparer.OrdinalIgnoreCase)
    {
        [".jpg"] = "image/jpeg", [".jpeg"] = "image/jpeg", [".png"] = "image/png", [".gif"] = "image/gif",
        [".webp"] = "image/webp", [".heic"] = "image/heic", [".bmp"] = "image/bmp", [".svg"] = "image/svg+xml",
        [".mp4"] = "video/mp4", [".m4v"] = "video/x-m4v", [".mov"] = "video/quicktime", [".webm"] = "video/webm",
        [".mkv"] = "video/x-matroska", [".avi"] = "video/x-msvideo",
        [".mp3"] = "audio/mpeg", [".m4a"] = "audio/mp4", [".wav"] = "audio/wav", [".flac"] = "audio/flac",
        [".pdf"] = "application/pdf", [".txt"] = "text/plain; charset=utf-8", [".md"] = "text/markdown; charset=utf-8",
        [".json"] = "application/json", [".html"] = "text/html; charset=utf-8", [".zip"] = "application/zip",
    };
    public static string For(string name) => Map.TryGetValue(System.IO.Path.GetExtension(name), out var m) ? m : "application/octet-stream";
}
