using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;

namespace LocalFiles.Core;

public sealed class PeerException(int status, string message) : Exception(message)
{
    public int Status { get; } = status;
}

/// Talks to another device's LocalFiles server.
public sealed class PeerClient : IDisposable
{
    readonly HttpClient _http;
    public PeerInfo Peer { get; }
    public string ClientName { get; }
    public string? Token { get; private set; }

    public PeerClient(PeerInfo peer, string clientName)
    {
        Peer = peer;
        ClientName = clientName;
        _http = new HttpClient(new SocketsHttpHandler
        {
            ConnectTimeout = TimeSpan.FromSeconds(5),
            PooledConnectionIdleTimeout = TimeSpan.FromSeconds(15),
            UseProxy = false,
        })
        { BaseAddress = peer.BaseUri, Timeout = Timeout.InfiniteTimeSpan };
    }

    public void Dispose() => _http.Dispose();

    static string Qs(params (string k, string v)[] q) =>
        "?" + string.Join("&", q.Select(p => $"{Uri.EscapeDataString(p.k)}={Uri.EscapeDataString(p.v)}"));

    /// GETs /api/info at an address. Returns null if no LocalFiles device answers.
    public static async Task<PeerInfo?> ProbeAsync(string host, int port, TimeSpan? timeout = null, bool manual = false)
    {
        using var http = new HttpClient(new SocketsHttpHandler { UseProxy = false, ConnectTimeout = timeout ?? TimeSpan.FromSeconds(2) })
        { Timeout = timeout ?? TimeSpan.FromSeconds(2) };
        try
        {
            var info = await http.GetFromJsonAsync<InfoResponse>(new UriBuilder("http", host, port, "/api/info").Uri, Protocol.Json);
            if (info?.App != Protocol.AppId) return null;
            return new PeerInfo(info.Id, info.Name, info.Platform, host, port, manual);
        }
        catch { return null; }
    }

    async Task<JsonElement> Call(HttpMethod method, string pathAndQuery, object? body = null, bool auth = true, CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(method, pathAndQuery);
        if (auth && Token != null) req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        if (body != null) req.Content = new StringContent(JsonSerializer.Serialize(body), System.Text.Encoding.UTF8, "application/json");
        using var res = await _http.SendAsync(req, ct);
        var text = await res.Content.ReadAsStringAsync(ct);
        JsonElement j = default;
        if (text.Length > 0) j = JsonDocument.Parse(text).RootElement.Clone();
        if (res.StatusCode != HttpStatusCode.OK) throw new PeerException((int)res.StatusCode, ErrorText(j, res));
        return j;
    }

    static string ErrorText(JsonElement j, HttpResponseMessage res) =>
        j.ValueKind == JsonValueKind.Object && j.TryGetProperty("error", out var e) ? e.GetString() ?? "" : $"Error {(int)res.StatusCode}";

    public async Task LoginAsync(string pin, CancellationToken ct = default)
    {
        var ch = await Call(HttpMethod.Get, "/api/challenge", auth: false, ct: ct);
        var nonce = ch.GetProperty("nonce").GetString()!;
        var r = await Call(HttpMethod.Post, "/api/auth",
            new { nonce, proof = FileServer.PinProof(pin, nonce), clientName = ClientName }, auth: false, ct: ct);
        Token = r.GetProperty("token").GetString();
    }

    public async Task<(List<RemoteRoot> Roots, bool AllowUploads)> RootsAsync()
    {
        var j = await Call(HttpMethod.Get, "/api/roots");
        var roots = j.GetProperty("roots").EnumerateArray()
            .Select(r => new RemoteRoot(r.GetProperty("id").GetString()!, r.GetProperty("name").GetString()!)).ToList();
        return (roots, j.TryGetProperty("allowUploads", out var a) && a.GetBoolean());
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

    public async Task<string> MkdirAsync(string root, string path, string name)
    {
        var j = await Call(HttpMethod.Post, "/api/mkdir" + Qs(("root", root), ("path", path), ("name", name)));
        return j.GetProperty("path").GetString()!;
    }

    /// Downloads a remote file to destPath (via a .part file).
    public async Task DownloadAsync(string root, string path, string destPath, IProgress<(long done, long total)>? progress = null, CancellationToken ct = default)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, "/api/file" + Qs(("root", root), ("path", path)));
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        using var res = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (res.StatusCode != HttpStatusCode.OK)
        {
            var text = await res.Content.ReadAsStringAsync(ct);
            JsonElement j = default;
            try { j = JsonDocument.Parse(text).RootElement.Clone(); } catch { }
            throw new PeerException((int)res.StatusCode, ErrorText(j, res));
        }
        long total = res.Content.Headers.ContentLength ?? -1;
        Directory.CreateDirectory(Path.GetDirectoryName(destPath)!);
        var part = destPath + ".part";
        long done = 0;
        try
        {
            await using (var src = await res.Content.ReadAsStreamAsync(ct))
            await using (var dst = new FileStream(part, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16, true))
            {
                var buf = new byte[1 << 16];
                int n;
                var lastReport = DateTime.MinValue;
                while ((n = await src.ReadAsync(buf, ct)) > 0)
                {
                    await dst.WriteAsync(buf.AsMemory(0, n), ct);
                    done += n;
                    if (DateTime.UtcNow - lastReport > TimeSpan.FromMilliseconds(100)) { progress?.Report((done, total)); lastReport = DateTime.UtcNow; }
                }
            }
            if (total >= 0 && done != total) throw new PeerException(0, "Connection lost during download");
            File.Move(part, destPath, true);
            progress?.Report((done, total));
        }
        catch
        {
            try { File.Delete(part); } catch { }
            throw;
        }
    }

    /// Uploads a local file into a remote folder; returns the name it was saved as.
    public async Task<string> UploadAsync(string root, string dirPath, string localFile, string? name = null,
        IProgress<(long done, long total)>? progress = null, CancellationToken ct = default)
    {
        await using var f = new FileStream(localFile, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16, true);
        var content = new ProgressStreamContent(f, progress);
        content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        content.Headers.ContentLength = f.Length;
        using var req = new HttpRequestMessage(HttpMethod.Put,
            "/api/upload" + Qs(("root", root), ("path", dirPath), ("name", name ?? Path.GetFileName(localFile))))
        { Content = content };
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        using var res = await _http.SendAsync(req, ct);
        var text = await res.Content.ReadAsStringAsync(ct);
        JsonElement j = default;
        try { j = JsonDocument.Parse(text).RootElement.Clone(); } catch { }
        if (res.StatusCode != HttpStatusCode.OK) throw new PeerException((int)res.StatusCode, ErrorText(j, res));
        return j.GetProperty("name").GetString()!;
    }

    sealed class ProgressStreamContent(Stream s, IProgress<(long, long)>? progress) : HttpContent
    {
        protected override async Task SerializeToStreamAsync(Stream target, TransportContext? context, CancellationToken ct)
        {
            var buf = new byte[1 << 16];
            long done = 0, total = s.Length;
            int n;
            var last = DateTime.MinValue;
            while ((n = await s.ReadAsync(buf, ct)) > 0)
            {
                await target.WriteAsync(buf.AsMemory(0, n), ct);
                done += n;
                if (DateTime.UtcNow - last > TimeSpan.FromMilliseconds(100)) { progress?.Report((done, total)); last = DateTime.UtcNow; }
            }
            progress?.Report((done, total));
        }
        protected override Task SerializeToStreamAsync(Stream target, TransportContext? context) => SerializeToStreamAsync(target, context, default);
        protected override bool TryComputeLength(out long length) { length = s.Length; return true; }
    }
}
