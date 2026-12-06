using System.Net;
using System.Net.Http.Headers;
using System.Net.Security;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;

namespace LocalFiles.Core;

public sealed class PeerException(int status, string message) : Exception(message)
{
    public int Status { get; } = status;
}

/// Talks to another device's LocalFiles server over TLS, checking its certificate fingerprint (docs/PROTOCOL.md section 3).
public sealed class PeerClient : IDisposable
{
    readonly HttpClient _http;
    readonly object _fpLock = new();
    string? _fingerprint;
    public PeerInfo Peer { get; }
    public string ClientName { get; }
    public string ClientId { get; }
    public string? Token { get; private set; }

    /// The server's certificate fingerprint. Fixed after the first connection (or up front, for trusted devices).
    public string? Fingerprint { get { lock (_fpLock) return _fingerprint; } }

    /// pinnedFingerprint: the fingerprint saved for a trusted device. Any other certificate is refused.
    public PeerClient(PeerInfo peer, string clientName, string clientId = "", string? pinnedFingerprint = null)
    {
        Peer = peer;
        ClientName = clientName;
        ClientId = clientId;
        _fingerprint = string.IsNullOrEmpty(pinnedFingerprint) ? null : pinnedFingerprint;
        _http = new HttpClient(new SocketsHttpHandler
        {
            ConnectTimeout = TimeSpan.FromSeconds(5),
            PooledConnectionIdleTimeout = TimeSpan.FromSeconds(15),
            MaxConnectionsPerServer = 6,
            UseProxy = false,
            SslOptions = new SslClientAuthenticationOptions { RemoteCertificateValidationCallback = (_, cert, _, _) => CheckCert(cert) },
        })
        { BaseAddress = peer.BaseUri, Timeout = Timeout.InfiniteTimeSpan };
    }

    /// Set when a certificate was refused because it doesn't match the pinned one.
    public bool IdentityChanged { get; private set; }

    bool CheckCert(X509Certificate? cert)
    {
        if (cert == null) return false;
        var fp = Identity.Fingerprint(cert);
        lock (_fpLock)
        {
            if (_fingerprint == null) { _fingerprint = fp; return true; }
            if (_fingerprint == fp) return true;
            IdentityChanged = true;
            return false;
        }
    }

    public void Dispose() => _http.Dispose();

    static string Qs(params (string k, string v)[] q) =>
        "?" + string.Join("&", q.Select(p => $"{Uri.EscapeDataString(p.k)}={Uri.EscapeDataString(p.v)}"));

    /// GETs /api/info at an address. Returns null if no LocalFiles v2 device answers.
    public static async Task<PeerInfo?> ProbeAsync(string host, int port, TimeSpan? timeout = null, bool manual = false)
    {
        string? seen = null;
        using var http = new HttpClient(new SocketsHttpHandler
        {
            UseProxy = false,
            ConnectTimeout = timeout ?? TimeSpan.FromSeconds(3),
            SslOptions = new SslClientAuthenticationOptions
            {
                RemoteCertificateValidationCallback = (_, cert, _, _) => { if (cert != null) seen = Identity.Fingerprint(cert); return cert != null; },
            },
        })
        { Timeout = timeout ?? TimeSpan.FromSeconds(3) };
        try
        {
            var text = await http.GetStringAsync(new UriBuilder("https", host, port, "/api/info").Uri);
            var info = JsonSerializer.Deserialize<InfoResponse>(text, Protocol.Json);
            if (info?.App != Protocol.AppId || info.Protocol < 2 || seen == null) return null;
            return new PeerInfo(info.Id, info.Name, info.Platform, host, port, manual, seen, info.Features ?? []);
        }
        catch { return null; }
    }

    PeerException Wrap(Exception e)
    {
        if (e is PeerException p) return p;
        if (IdentityChanged) return new PeerException(495, $"{Peer.Name}'s identity changed. If you reinstalled LocalFiles there, forget this device and sign in again with the PIN.");
        return new PeerException(0, $"Can't reach {Peer.Name}: {Inner(e).Message}");
    }

    static Exception Inner(Exception e) { while (e.InnerException != null) e = e.InnerException; return e; }

    async Task<JsonElement> Call(HttpMethod method, string pathAndQuery, object? body = null, bool auth = true, CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(method, pathAndQuery);
        if (auth && Token != null) req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        if (body != null) req.Content = new StringContent(JsonSerializer.Serialize(body), System.Text.Encoding.UTF8, "application/json");
        else if (method == HttpMethod.Post) req.Content = new ByteArrayContent([]);
        HttpResponseMessage res;
        try { res = await _http.SendAsync(req, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception e) { throw Wrap(e); }
        using var _ = res;
        var text = await res.Content.ReadAsStringAsync(ct);
        JsonElement j = default;
        try { if (text.Length > 0) j = JsonDocument.Parse(text).RootElement.Clone(); } catch { }
        if (res.StatusCode != HttpStatusCode.OK) throw new PeerException((int)res.StatusCode, ErrorText(j, res));
        return j;
    }

    static string ErrorText(JsonElement j, HttpResponseMessage res) =>
        j.ValueKind == JsonValueKind.Object && j.TryGetProperty("error", out var e) ? e.GetString() ?? "" : $"Error {(int)res.StatusCode}";

    async Task<string> Nonce(CancellationToken ct)
    {
        var ch = await Call(HttpMethod.Get, "/api/challenge", auth: false, ct: ct);
        return ch.GetProperty("nonce").GetString()!;
    }

    /// Signs in with the PIN. With remember, returns the device key to save for PIN-free sign-in.
    public async Task<string?> LoginAsync(string pin, bool remember = false, CancellationToken ct = default)
    {
        var nonce = await Nonce(ct);
        var fp = Fingerprint ?? throw new PeerException(0, "No certificate seen");
        var r = await Call(HttpMethod.Post, "/api/auth",
            new { nonce, proof = FileServer.PinProof(pin, nonce, fp), clientId = ClientId, clientName = ClientName, remember }, auth: false, ct: ct);
        Token = r.GetProperty("token").GetString();
        return r.TryGetProperty("deviceKey", out var k) && k.ValueKind == JsonValueKind.String ? k.GetString() : null;
    }

    /// Signs in as a trusted device. Throws PeerException 401 if the server no longer trusts us.
    public async Task LoginWithDeviceKeyAsync(string deviceKey, CancellationToken ct = default)
    {
        var nonce = await Nonce(ct);
        var fp = Fingerprint ?? throw new PeerException(0, "No certificate seen");
        var r = await Call(HttpMethod.Post, "/api/auth/device",
            new { nonce, clientId = ClientId, proof = FileServer.DeviceProof(deviceKey, nonce, fp) }, auth: false, ct: ct);
        Token = r.GetProperty("token").GetString();
    }

    public async Task<(List<RemoteRoot> Roots, bool Clipboard)> RootsAsync()
    {
        var j = await Call(HttpMethod.Get, "/api/roots");
        var roots = j.GetProperty("roots").EnumerateArray()
            .Select(r => new RemoteRoot(r.GetProperty("id").GetString()!, r.GetProperty("name").GetString()!,
                r.TryGetProperty("readOnly", out var ro) && ro.ValueKind == JsonValueKind.True)).ToList();
        return (roots, j.TryGetProperty("clipboard", out var c) && c.ValueKind == JsonValueKind.True);
    }

    public async Task<List<RemoteEntry>> ListAsync(string root, string path, CancellationToken ct = default)
    {
        var j = await Call(HttpMethod.Get, "/api/list" + Qs(("root", root), ("path", path)), ct: ct);
        return j.GetProperty("entries").Deserialize<List<RemoteEntry>>(Protocol.Json)!;
    }

    public async Task<(List<RemoteEntry> Results, bool Truncated)> SearchAsync(string root, string path, string q, CancellationToken ct = default)
    {
        var j = await Call(HttpMethod.Get, "/api/search" + Qs(("root", root), ("path", path), ("q", q)), ct: ct);
        return (j.GetProperty("results").Deserialize<List<RemoteEntry>>(Protocol.Json)!,
                j.TryGetProperty("truncated", out var t) && t.GetBoolean());
    }

    public async Task<(List<RemoteEntry> Entries, bool Truncated)> ManifestAsync(string root, string path, CancellationToken ct = default)
    {
        var j = await Call(HttpMethod.Get, "/api/manifest" + Qs(("root", root), ("path", path)), ct: ct);
        return (j.GetProperty("entries").Deserialize<List<RemoteEntry>>(Protocol.Json)!,
                j.TryGetProperty("truncated", out var t) && t.GetBoolean());
    }

    public async Task<string> MkdirAsync(string root, string path, string name, CancellationToken ct = default)
    {
        var j = await Call(HttpMethod.Post, "/api/mkdir" + Qs(("root", root), ("path", path), ("name", name)), ct: ct);
        return j.GetProperty("path").GetString()!;
    }

    public Task DeleteAsync(string root, string path, CancellationToken ct = default) =>
        Call(HttpMethod.Post, "/api/delete" + Qs(("root", root), ("path", path)), ct: ct);

    public async Task<string> GetClipboardAsync(CancellationToken ct = default) =>
        (await Call(HttpMethod.Get, "/api/clipboard", ct: ct)).GetProperty("text").GetString() ?? "";

    public Task SetClipboardAsync(string text, CancellationToken ct = default) =>
        Call(HttpMethod.Post, "/api/clipboard", new { text }, ct: ct);

    /// A JPEG thumbnail, or null if the server can't make one.
    public async Task<byte[]?> ThumbAsync(string root, string path, int size = 256, CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, "/api/thumb" + Qs(("root", root), ("path", path), ("size", size.ToString())));
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        try
        {
            using var res = await _http.SendAsync(req, ct);
            return res.StatusCode == HttpStatusCode.OK ? await res.Content.ReadAsByteArrayAsync(ct) : null;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch { return null; }
    }

    /// The URL of a file, for streaming previews. Sends the token as a query parameter.
    public Uri FileUri(string root, string path) =>
        new(_http.BaseAddress!, "/api/file" + Qs(("root", root), ("path", path), ("t", Token ?? "")));

    static bool Transient(Exception e) =>
        e is PeerException { Status: 0 } || e is HttpRequestException || e is IOException;

    /// Downloads a remote file to destPath. Keeps the partial file (destPath.lfpart) and resumes it,
    /// retrying through dropped connections.
    public async Task DownloadAsync(string root, string path, string destPath, IProgress<(long done, long total)>? progress = null, CancellationToken ct = default)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(destPath)!);
        var part = destPath + ".lfpart";
        var tagFile = part + ".etag";
        for (int attempt = 0; ; attempt++)
        {
            try
            {
                await DownloadOnce(root, path, destPath, part, tagFile, progress, ct);
                return;
            }
            catch (Exception e) when (!ct.IsCancellationRequested && Transient(e) && !IdentityChanged && attempt < 8)
            {
                await Task.Delay(TimeSpan.FromSeconds(Math.Min(30, 1 << attempt)), ct);
            }
            catch (OperationCanceledException)
            {
                // Keep the partial file so the next attempt resumes.
                throw;
            }
            catch (Exception e)
            {
                if (e is PeerException { Status: 404 or 403 or 400 })
                {
                    try { File.Delete(part); } catch { }
                    try { File.Delete(tagFile); } catch { }
                }
                throw Wrap(e);
            }
        }
    }

    async Task DownloadOnce(string root, string path, string destPath, string part, string tagFile,
        IProgress<(long done, long total)>? progress, CancellationToken ct)
    {
        long have = File.Exists(part) ? new FileInfo(part).Length : 0;
        string? etag = have > 0 && File.Exists(tagFile) ? File.ReadAllText(tagFile) : null;
        if (etag == null) have = 0;
        using var req = new HttpRequestMessage(HttpMethod.Get, "/api/file" + Qs(("root", root), ("path", path)));
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        if (have > 0)
        {
            req.Headers.Range = new RangeHeaderValue(have, null);
            req.Headers.TryAddWithoutValidation("If-Range", etag);
        }
        HttpResponseMessage res;
        try { res = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception e) { throw Wrap(e); }
        using var _ = res;
        if (res.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable)
        {
            // We already have every byte (or the file shrank): start over.
            File.Delete(part); File.Delete(tagFile);
            throw new PeerException(0, "Restarting download");
        }
        if (res.StatusCode != HttpStatusCode.OK && res.StatusCode != HttpStatusCode.PartialContent)
        {
            var text = await res.Content.ReadAsStringAsync(ct);
            JsonElement j = default;
            try { j = JsonDocument.Parse(text).RootElement.Clone(); } catch { }
            throw new PeerException((int)res.StatusCode, ErrorText(j, res));
        }
        bool resumed = res.StatusCode == HttpStatusCode.PartialContent;
        if (!resumed) have = 0;
        var newTag = res.Headers.ETag?.ToString();
        if (newTag != null) File.WriteAllText(tagFile, newTag);
        long total = resumed ? res.Content.Headers.ContentRange?.Length ?? -1 : res.Content.Headers.ContentLength ?? -1;
        long done = have;
        await using (var src = await res.Content.ReadAsStreamAsync(ct))
        await using (var dst = new FileStream(part, resumed ? FileMode.OpenOrCreate : FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16, true))
        {
            if (resumed) { dst.SetLength(have); dst.Seek(have, SeekOrigin.Begin); }
            var buf = new byte[1 << 16];
            int n;
            var lastReport = DateTime.MinValue;
            try
            {
                while ((n = await src.ReadAsync(buf, ct)) > 0)
                {
                    await dst.WriteAsync(buf.AsMemory(0, n), ct);
                    done += n;
                    if (DateTime.UtcNow - lastReport > TimeSpan.FromMilliseconds(100)) { progress?.Report((done, total)); lastReport = DateTime.UtcNow; }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch (Exception e) { throw new PeerException(0, Inner(e).Message); }
        }
        if (total >= 0 && done != total) throw new PeerException(0, "Connection lost during download");
        var mtime = res.Content.Headers.LastModified;
        File.Move(part, destPath, true);
        try { File.Delete(tagFile); } catch { }
        if (mtime is { } m) try { File.SetLastWriteTimeUtc(destPath, m.UtcDateTime); } catch { }
        progress?.Report((done, total));
    }

    /// Uploads a local file into a remote folder; returns the name it was saved as.
    /// Large files go in resumable 8 MB chunks that survive dropped connections.
    public async Task<string> UploadAsync(string root, string dirPath, string localFile, string? name = null,
        IProgress<(long done, long total)>? progress = null, CancellationToken ct = default, bool overwrite = false)
    {
        name ??= Path.GetFileName(localFile);
        var info = new FileInfo(localFile);
        long size = info.Length;
        long mtime = new DateTimeOffset(info.LastWriteTimeUtc).ToUnixTimeMilliseconds();
        if (size <= FileServer.SmallUploadLimit && !overwrite)
        {
            for (int attempt = 0; ; attempt++)
            {
                try { return await UploadSmall(root, dirPath, localFile, name, progress, ct); }
                catch (Exception e) when (!ct.IsCancellationRequested && Transient(e) && !IdentityChanged && attempt < 5)
                {
                    await Task.Delay(TimeSpan.FromSeconds(1 << attempt), ct);
                }
            }
        }
        var start = await Call(HttpMethod.Post, "/api/upload/start",
            new { root, path = dirPath, name, size, mtime, overwrite }, ct: ct);
        var id = start.GetProperty("id").GetString()!;
        if (start.TryGetProperty("done", out var d0) && d0.ValueKind == JsonValueKind.True) return start.GetProperty("name").GetString()!;
        long offset = 0;
        const int chunk = 8 << 20;
        var buf = new byte[chunk];
        await using var f = new FileStream(localFile, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16, true);
        int failures = 0;
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                f.Seek(offset, SeekOrigin.Begin);
                int len = 0, n;
                while (len < chunk && (n = await f.ReadAsync(buf.AsMemory(len, chunk - len), ct)) > 0) len += n;
                if (len == 0 && offset < size) throw new IOException("The file got shorter while sending");
                var content = new ProgressContent(buf, len, offset, size, progress);
                using var req = new HttpRequestMessage(HttpMethod.Put, "/api/upload/chunk" + Qs(("id", id), ("offset", offset.ToString()))) { Content = content };
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
                using var res = await _http.SendAsync(req, ct);
                var text = await res.Content.ReadAsStringAsync(ct);
                JsonElement j = default;
                try { j = JsonDocument.Parse(text).RootElement.Clone(); } catch { }
                if (res.StatusCode == HttpStatusCode.Conflict && j.ValueKind == JsonValueKind.Object && j.TryGetProperty("offset", out var o))
                {
                    offset = o.GetInt64();
                    continue;
                }
                if (res.StatusCode != HttpStatusCode.OK) throw new PeerException((int)res.StatusCode, ErrorText(j, res));
                offset = j.GetProperty("offset").GetInt64();
                failures = 0;
                progress?.Report((offset, size));
                if (j.TryGetProperty("done", out var done) && done.ValueKind == JsonValueKind.True) return j.GetProperty("name").GetString()!;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch (Exception e) when (e is not PeerException { Status: > 0 } && !IdentityChanged && ++failures < 10)
            {
                await Task.Delay(TimeSpan.FromSeconds(Math.Min(30, 1 << failures)), ct);
                try
                {
                    var st = await Call(HttpMethod.Get, "/api/upload/status" + Qs(("id", id)), ct: ct);
                    offset = st.GetProperty("offset").GetInt64();
                }
                catch (PeerException pe) when (pe.Status == 404) { throw new PeerException(0, "The upload expired on the other device"); }
                catch (PeerException) { /* still offline: try again */ }
            }
            catch (Exception e) { throw Wrap(e); }
        }
    }

    async Task<string> UploadSmall(string root, string dirPath, string localFile, string name, IProgress<(long done, long total)>? progress, CancellationToken ct)
    {
        await using var f = new FileStream(localFile, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16, true);
        var bytes = new byte[f.Length];
        await f.ReadExactlyAsync(bytes, ct);
        using var req = new HttpRequestMessage(HttpMethod.Put,
            "/api/upload" + Qs(("root", root), ("path", dirPath), ("name", name)))
        { Content = new ProgressContent(bytes, bytes.Length, 0, bytes.Length, progress) };
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        HttpResponseMessage res;
        try { res = await _http.SendAsync(req, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception e) { throw Wrap(e); }
        using var _ = res;
        var text = await res.Content.ReadAsStringAsync(ct);
        JsonElement j = default;
        try { j = JsonDocument.Parse(text).RootElement.Clone(); } catch { }
        if (res.StatusCode != HttpStatusCode.OK) throw new PeerException((int)res.StatusCode, ErrorText(j, res));
        return j.GetProperty("name").GetString()!;
    }

    sealed class ProgressContent : HttpContent
    {
        readonly byte[] _buf; readonly int _len; readonly long _base, _total; readonly IProgress<(long, long)>? _progress;
        public ProgressContent(byte[] buf, int len, long @base, long total, IProgress<(long, long)>? progress)
        {
            _buf = buf; _len = len; _base = @base; _total = total; _progress = progress;
            Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
            Headers.ContentLength = len;
        }
        protected override async Task SerializeToStreamAsync(Stream target, TransportContext? context, CancellationToken ct)
        {
            var last = DateTime.MinValue;
            for (int off = 0; off < _len; off += 1 << 16)
            {
                int n = Math.Min(1 << 16, _len - off);
                await target.WriteAsync(_buf.AsMemory(off, n), ct);
                if (DateTime.UtcNow - last > TimeSpan.FromMilliseconds(100)) { _progress?.Report((_base + off + n, _total)); last = DateTime.UtcNow; }
            }
        }
        protected override Task SerializeToStreamAsync(Stream target, TransportContext? context) => SerializeToStreamAsync(target, context, default);
        protected override bool TryComputeLength(out long length) { length = _len; return true; }
    }
}
