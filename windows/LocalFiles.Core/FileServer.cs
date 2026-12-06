using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace LocalFiles.Core;

public sealed record SharedRoot(string Id, string Name, string Path);

/// Thrown by handlers to send an error status to the client.
public sealed class HttpError(int status, string message) : Exception(message)
{
    public int Status { get; } = status;
}

/// Serves this device's shared folders to other LocalFiles devices.
public sealed class FileServer : IDisposable
{
    sealed class Session(string clientName, string address)
    {
        public string ClientName { get; } = clientName;
        public string Address { get; } = address;
    }

    readonly ConcurrentDictionary<string, DateTime> _nonces = new();
    readonly ConcurrentDictionary<string, Session> _sessions = new();
    readonly ConcurrentDictionary<string, int> _failures = new();
    readonly ConcurrentDictionary<string, DateTime> _lockedUntil = new();
    TcpListener? _listener;
    CancellationTokenSource? _cts;
    string _pin;

    public string DeviceId { get; }
    public string DeviceName { get; set; }
    public string Platform { get; }
    public bool AllowUploads { get; set; }
    public IReadOnlyList<SharedRoot> Roots { get; set; }
    public int Port { get; private set; }
    public bool Running => _listener != null;

    /// Raised (on a background thread) for things the host may want to show.
    public event Action<string>? Activity;

    public FileServer(string deviceId, string deviceName, string platform, string pin, IReadOnlyList<SharedRoot> roots, bool allowUploads = true)
    {
        DeviceId = deviceId; DeviceName = deviceName; Platform = platform; _pin = pin; Roots = roots; AllowUploads = allowUploads;
    }

    public string Pin
    {
        get => _pin;
        set { if (value != _pin) { _pin = value; _sessions.Clear(); } }
    }

    public IReadOnlyList<string> ConnectedClients =>
        _sessions.Values.Select(s => $"{s.ClientName} ({s.Address})").Distinct().ToList();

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
            catch { break; }
            _ = Task.Run(() => HandleConnection(c, ct), ct);
        }
    }

    async Task HandleConnection(TcpClient client, CancellationToken ct)
    {
        using var _ = client;
        client.NoDelay = true;
        var remote = (client.Client.RemoteEndPoint as IPEndPoint)?.Address ?? IPAddress.None;
        if (remote.IsIPv4MappedToIPv6) remote = remote.MapToIPv4();
        var stream = client.GetStream();
        try
        {
            while (!ct.IsCancellationRequested)
            {
                using var idle = CancellationTokenSource.CreateLinkedTokenSource(ct);
                idle.CancelAfter(TimeSpan.FromSeconds(30));
                var req = await HttpRequest.ReadAsync(stream, remote, idle.Token);
                if (req == null) return;
                bool ok = await Handle(req, stream, ct);
                await ((LimitedStream)req.Body).DrainAsync(ct);
                if (!ok || !req.KeepAlive) return;
            }
        }
        catch { /* connection dropped */ }
    }

    /// Returns false if the connection must be closed (e.g. a failed streaming response).
    async Task<bool> Handle(HttpRequest req, Stream s, CancellationToken ct)
    {
        try
        {
            switch (req.Method, req.Path)
            {
                case ("GET", "/api/info"):
                    await Json(s, req, new { app = Protocol.AppId, protocol = Protocol.Version, id = DeviceId, name = DeviceName, platform = Platform });
                    return true;
                case ("GET", "/api/challenge"):
                    await Challenge(s, req);
                    return true;
                case ("POST", "/api/auth"):
                    await Auth(s, req, ct);
                    return true;
            }
            var session = Authorize(req);
            switch (req.Method, req.Path)
            {
                case ("GET", "/api/roots"):
                    await Json(s, req, new { roots = Roots.Select(r => new { id = r.Id, name = r.Name }), allowUploads = AllowUploads });
                    return true;
                case ("GET", "/api/list"):
                    await List(s, req);
                    return true;
                case ("GET", "/api/search"):
                    await Search(s, req, ct);
                    return true;
                case ("GET", "/api/file"):
                    return await Download(s, req, session, ct);
                case ("PUT", "/api/upload"):
                    await Upload(s, req, session, ct);
                    return true;
                case ("POST", "/api/mkdir"):
                    await Mkdir(s, req);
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
            await Error(s, req, e.Status, e.Message);
        }
        catch (UnauthorizedAccessException)
        {
            await Error(s, req, 403, "Permission denied");
        }
        catch (FileNotFoundException) { await Error(s, req, 404, "Not found"); }
        catch (DirectoryNotFoundException) { await Error(s, req, 404, "Not found"); }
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

    public static string PinProof(string pin, string nonce)
    {
        using var h = new HMACSHA256(Encoding.UTF8.GetBytes(pin));
        return Convert.ToHexString(h.ComputeHash(Encoding.UTF8.GetBytes(nonce))).ToLowerInvariant();
    }

    Task Challenge(Stream s, HttpRequest req)
    {
        var now = DateTime.UtcNow;
        foreach (var kv in _nonces.Where(kv => now - kv.Value > TimeSpan.FromMinutes(2)).ToList()) _nonces.TryRemove(kv.Key, out var _r);
        var nonce = RandomToken(16);
        _nonces[nonce] = now;
        return Json(s, req, new { nonce });
    }

    async Task Auth(Stream s, HttpRequest req, CancellationToken ct)
    {
        var ip = req.RemoteAddress.ToString();
        if (_lockedUntil.TryGetValue(ip, out var until) && DateTime.UtcNow < until)
            throw new HttpError(429, $"Too many wrong PINs. Try again in {(int)(until - DateTime.UtcNow).TotalSeconds + 1} s.");
        if (req.ContentLength > 64 * 1024) throw new HttpError(400, "Too large");
        using var doc = await JsonDocument.ParseAsync(req.Body, cancellationToken: ct);
        string Str(string k) => doc.RootElement.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
        var nonce = Str("nonce"); var proof = Str("proof"); var clientName = Str("clientName").Trim();
        if (!_nonces.TryRemove(nonce, out var _n)) throw new HttpError(400, "Challenge expired, try again");
        var expected = PinProof(_pin, nonce);
        if (!CryptographicOperations.FixedTimeEquals(Encoding.ASCII.GetBytes(proof), Encoding.ASCII.GetBytes(expected)))
        {
            int n = _failures.AddOrUpdate(ip, 1, (_, v) => v + 1);
            if (n >= 5) _lockedUntil[ip] = DateTime.UtcNow.AddSeconds(30 * (n - 4));
            Log($"Wrong PIN from {(clientName.Length > 0 ? clientName : ip)}");
            throw new HttpError(401, "Wrong PIN");
        }
        _failures.TryRemove(ip, out var _f);
        var token = RandomToken(32);
        var session = new Session(clientName.Length > 0 ? clientName : ip, ip);
        _sessions[token] = session;
        Log($"{session.ClientName} connected");
        await Json(s, req, new { token });
    }

    Session Authorize(HttpRequest req)
    {
        string? token = null;
        if (req.Headers.TryGetValue("Authorization", out var a) && a.StartsWith("Bearer ")) token = a[7..];
        else if (req.Query.TryGetValue("t", out var t)) token = t;
        if (token == null || !_sessions.TryGetValue(token, out var s)) throw new HttpError(401, "PIN required");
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

    async Task<bool> Download(Stream s, HttpRequest req, Session session, CancellationToken ct)
    {
        var root = Root(req);
        var abs = Resolve(root, req.Q("path"));
        if (!File.Exists(abs)) throw new HttpError(404, "Not a file");
        await using var f = new FileStream(abs, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16, true);
        var name = System.IO.Path.GetFileName(abs);
        Log($"{session.ClientName} is downloading {name}");
        await HttpResponse.WriteHeadAsync(s, 200, "application/octet-stream", f.Length,
            [new("Content-Disposition", $"attachment; filename*=UTF-8''{Uri.EscapeDataString(name)}")], req.KeepAlive, ct);
        try
        {
            await f.CopyToAsync(s, 1 << 16, ct);
            await s.FlushAsync(ct);
            return true;
        }
        catch { return false; } // headers already sent: just drop the connection
    }

    static void CheckName(string name)
    {
        if (name.Length == 0 || name == "." || name == ".." || name.IndexOfAny(['/', '\\', '\0', ':']) >= 0)
            throw new HttpError(400, "Invalid name");
    }

    async Task Upload(Stream s, HttpRequest req, Session session, CancellationToken ct)
    {
        if (!AllowUploads) throw new HttpError(403, "This device does not accept uploads");
        var root = Root(req);
        var name = req.Q("name").Trim();
        CheckName(name);
        var dirAbs = Resolve(root, req.Q("path"));
        if (!Directory.Exists(dirAbs)) throw new HttpError(404, "Folder not found");
        var target = FreeName(dirAbs, name);
        var part = System.IO.Path.Combine(dirAbs, $".{System.IO.Path.GetFileName(target)}.localfiles-part");
        try
        {
            await using (var f = new FileStream(part, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16, true))
                await req.Body.CopyToAsync(f, 1 << 16, ct);
            if (req.ContentLength >= 0 && new FileInfo(part).Length != req.ContentLength) throw new HttpError(400, "Upload incomplete");
            File.Move(part, target);
        }
        catch
        {
            try { File.Delete(part); } catch { }
            throw;
        }
        Log($"{session.ClientName} sent you {System.IO.Path.GetFileName(target)}");
        await Json(s, req, new { name = System.IO.Path.GetFileName(target), path = RelOf(root, target) });
    }

    Task Mkdir(Stream s, HttpRequest req)
    {
        if (!AllowUploads) throw new HttpError(403, "This device does not accept uploads");
        var root = Root(req);
        var name = req.Q("name").Trim();
        CheckName(name);
        var dirAbs = Resolve(root, req.Q("path"));
        var target = System.IO.Path.Combine(dirAbs, name);
        if (Directory.Exists(target) || File.Exists(target)) throw new HttpError(409, "Already exists");
        Directory.CreateDirectory(target);
        return Json(s, req, new { path = RelOf(root, target) });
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
