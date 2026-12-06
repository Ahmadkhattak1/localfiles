using System.Security.Cryptography.X509Certificates;
using LocalFiles.Core;
using Xunit;

public sealed class ServerTests : IDisposable
{
    static readonly X509Certificate2 Cert = Identity.LoadOrCreate(Path.Combine(Path.GetTempPath(), "lf-test-cert.pfx"), "dev-1");
    readonly string _tmp, _shared, _ro;
    readonly FileServer _server;
    readonly PeerInfo _peer;
    string _clip = "server clip";

    public ServerTests()
    {
        _tmp = Directory.CreateTempSubdirectory("lf").FullName;
        _shared = Path.Combine(_tmp, "shared");
        _ro = Path.Combine(_tmp, "ro");
        Directory.CreateDirectory(Path.Combine(_shared, "docs", "deep"));
        Directory.CreateDirectory(_ro);
        File.WriteAllText(Path.Combine(_ro, "keep.txt"), "keep");
        File.WriteAllText(Path.Combine(_shared, "hello.txt"), "hello world");
        File.WriteAllBytes(Path.Combine(_shared, "docs", "deep", "Report Final.pdf"), Enumerable.Range(0, 300_000).Select(i => (byte)i).ToArray());
        File.WriteAllText(Path.Combine(_tmp, "secret.txt"), "nope");
        _server = new FileServer("dev-1", "Test PC", "windows", "1234",
            [new SharedRoot("r0", "Shared", _shared), new SharedRoot("r1", "Read only", _ro, true)], Cert)
        {
            UploadTempDir = Path.Combine(_tmp, "uploads"),
            ClipboardRead = () => _clip,
            ClipboardWrite = t => { _clip = t; return true; },
        };
        var port = _server.Start(0);
        _peer = new PeerInfo("dev-1", "Test PC", "windows", "127.0.0.1", port);
    }

    public void Dispose()
    {
        _server.Stop();
        try { Directory.Delete(_tmp, true); } catch { }
    }

    async Task<PeerClient> SignedIn()
    {
        var c = new PeerClient(_peer, "Mac", "client-1");
        await c.LoginAsync("1234");
        return c;
    }

    [Fact]
    public async Task ProbeReturnsInfoAndFingerprint()
    {
        var info = await PeerClient.ProbeAsync("127.0.0.1", _peer.Port);
        Assert.Equal("Test PC", info?.Name);
        Assert.Equal("dev-1", info?.Id);
        Assert.Equal(_server.Fingerprint, info?.Fingerprint);
        Assert.Equal(64, _server.Fingerprint.Length);
        Assert.Contains("resume", info!.Features!);
    }

    [Fact]
    public async Task RequiresPin()
    {
        using var c = new PeerClient(_peer, "Mac", "client-1");
        var e = await Assert.ThrowsAsync<PeerException>(() => c.RootsAsync());
        Assert.Equal(401, e.Status);
        e = await Assert.ThrowsAsync<PeerException>(() => c.LoginAsync("0000"));
        Assert.Equal(401, e.Status);
        await c.LoginAsync("1234");
        var r = await c.RootsAsync();
        Assert.Equal(["Shared", "Read only"], r.Roots.Select(x => x.Name));
        Assert.True(r.Roots[1].ReadOnly);
        Assert.Equal(_server.Fingerprint, c.Fingerprint);
    }

    [Fact]
    public async Task RefusesWrongPinnedFingerprint()
    {
        using var c = new PeerClient(_peer, "Mac", "client-1", new string('a', 64));
        var e = await Assert.ThrowsAsync<PeerException>(() => c.LoginAsync("1234"));
        Assert.Equal(495, e.Status);
    }

    [Fact]
    public async Task PinProofIsBoundToFingerprint()
    {
        // A proof made for another certificate (what a relaying attacker would get) is refused.
        using var http = new HttpClient(new SocketsHttpHandler { SslOptions = new() { RemoteCertificateValidationCallback = (_, _, _, _) => true } });
        var baseUri = _peer.BaseUri;
        var nonce = System.Text.Json.JsonDocument.Parse(await http.GetStringAsync(new Uri(baseUri, "/api/challenge"))).RootElement.GetProperty("nonce").GetString()!;
        var proof = FileServer.PinProof("1234", nonce, new string('b', 64));
        var res = await http.PostAsync(new Uri(baseUri, "/api/auth"), new StringContent($"{{\"nonce\":\"{nonce}\",\"proof\":\"{proof}\",\"clientName\":\"x\"}}"));
        Assert.Equal(401, (int)res.StatusCode);
    }

    [Fact]
    public async Task TrustedDeviceSignsInWithoutPin()
    {
        string key;
        using (var c = new PeerClient(_peer, "Mac", "client-1"))
            key = (await c.LoginAsync("1234", remember: true))!;
        Assert.Equal(64, key.Length);
        Assert.Equal("client-1", Assert.Single(_server.TrustedDevices).ClientId);

        _server.Pin = "9999"; // PIN change doesn't remove trusted devices
        using var c2 = new PeerClient(_peer, "Mac", "client-1", _server.Fingerprint);
        await c2.LoginWithDeviceKeyAsync(key);
        await c2.RootsAsync();

        using var wrong = new PeerClient(_peer, "Evil", "client-2");
        Assert.Equal(401, (await Assert.ThrowsAsync<PeerException>(() => wrong.LoginWithDeviceKeyAsync(key))).Status);

        _server.RemoveTrusted("client-1");
        Assert.Equal(401, (await Assert.ThrowsAsync<PeerException>(() => c2.RootsAsync())).Status);
        Assert.Equal(401, (await Assert.ThrowsAsync<PeerException>(() => c2.LoginWithDeviceKeyAsync(key))).Status);
    }

    [Fact]
    public async Task LocksOutAfterWrongPins()
    {
        using var c = new PeerClient(_peer, "Attacker");
        for (int i = 0; i < 5; i++) await Assert.ThrowsAsync<PeerException>(() => c.LoginAsync("9999"));
        var e = await Assert.ThrowsAsync<PeerException>(() => c.LoginAsync("1234"));
        Assert.Equal(429, e.Status);
    }

    [Fact]
    public async Task ListSearchDownloadUpload()
    {
        using var c = await SignedIn();
        var top = await c.ListAsync("r0", "");
        Assert.Equal(new[] { "docs", "hello.txt" }, top.Select(e => e.Name).OrderBy(x => x));
        var deep = Assert.Single(await c.ListAsync("r0", "docs/deep"));
        Assert.Equal("docs/deep/Report Final.pdf", deep.Path);
        Assert.Equal(300_000, deep.Size);

        var s = await c.SearchAsync("r0", "", "report");
        Assert.Equal("docs/deep/Report Final.pdf", Assert.Single(s.Results).Path);

        var dest = Path.Combine(_tmp, "out", "r.pdf");
        await c.DownloadAsync("r0", "docs/deep/Report Final.pdf", dest);
        Assert.Equal(File.ReadAllBytes(Path.Combine(_shared, "docs", "deep", "Report Final.pdf")), File.ReadAllBytes(dest));

        var up = Path.Combine(_tmp, "up.bin");
        File.WriteAllBytes(up, new byte[123_456]);
        Assert.Equal("up.bin", await c.UploadAsync("r0", "docs", up));
        Assert.Equal("up (1).bin", await c.UploadAsync("r0", "docs", up));
        Assert.Equal(123_456, new FileInfo(Path.Combine(_shared, "docs", "up (1).bin")).Length);

        await c.MkdirAsync("r0", "", "New");
        Assert.True(Directory.Exists(Path.Combine(_shared, "New")));
        await Assert.ThrowsAsync<PeerException>(() => c.MkdirAsync("r0", "", "New"));
    }

    [Fact]
    public async Task ResumesPartialDownload()
    {
        using var c = await SignedIn();
        var src = File.ReadAllBytes(Path.Combine(_shared, "docs", "deep", "Report Final.pdf"));
        var info = new FileInfo(Path.Combine(_shared, "docs", "deep", "Report Final.pdf"));
        var dest = Path.Combine(_tmp, "resume.pdf");
        File.WriteAllBytes(dest + ".lfpart", src[..100_000]);
        File.WriteAllText(dest + ".lfpart.etag", FileServer.ETag(info));
        long firstReport = -1;
        await c.DownloadAsync("r0", "docs/deep/Report Final.pdf", dest, new SyncProgress(p => { if (firstReport < 0) firstReport = p.done; }));
        Assert.Equal(src, File.ReadAllBytes(dest));
        Assert.True(firstReport >= 100_000);
        Assert.False(File.Exists(dest + ".lfpart"));

        // A stale ETag means the file changed: start over.
        File.WriteAllBytes(dest + ".lfpart", new byte[5000]);
        File.WriteAllText(dest + ".lfpart.etag", "\"1-1\"");
        await c.DownloadAsync("r0", "docs/deep/Report Final.pdf", dest + "2");
        File.Move(dest + ".lfpart", dest + "2.lfpart", true);
        File.WriteAllText(dest + "2.lfpart.etag", "\"1-1\"");
        await c.DownloadAsync("r0", "docs/deep/Report Final.pdf", dest + "2");
        Assert.Equal(src, File.ReadAllBytes(dest + "2"));
    }

    sealed class SyncProgress(Action<(long done, long total)> a) : IProgress<(long done, long total)>
    {
        public void Report((long done, long total) v) => a(v);
    }

    [Fact]
    public async Task ChunkedUploadResumes()
    {
        using var c = await SignedIn();
        var big = Path.Combine(_tmp, "big.bin");
        var data = Enumerable.Range(0, 20_000_000).Select(i => (byte)(i * 7)).ToArray();
        File.WriteAllBytes(big, data);
        File.SetLastWriteTimeUtc(big, new DateTime(2020, 1, 2, 3, 4, 5, DateTimeKind.Utc));
        Assert.Equal("big.bin", await c.UploadAsync("r0", "docs", big));
        var saved = Path.Combine(_shared, "docs", "big.bin");
        Assert.Equal(data, File.ReadAllBytes(saved));
        Assert.Equal(new DateTime(2020, 1, 2, 3, 4, 5, DateTimeKind.Utc), File.GetLastWriteTimeUtc(saved));
        // overwrite replaces instead of renaming
        File.WriteAllBytes(big, data[..9_000_000]);
        Assert.Equal("big.bin", await c.UploadAsync("r0", "docs", big, overwrite: true));
        Assert.Equal(9_000_000, new FileInfo(saved).Length);
    }

    [Fact]
    public async Task ChunkAtWrongOffsetTellsTheRightOne()
    {
        using var c = await SignedIn();
        using var http = new HttpClient(new SocketsHttpHandler { SslOptions = new() { RemoteCertificateValidationCallback = (_, _, _, _) => true } }) { BaseAddress = _peer.BaseUri };
        http.DefaultRequestHeaders.Authorization = new("Bearer", c.Token);
        var start = await http.PostAsync("/api/upload/start", new StringContent("{\"root\":\"r0\",\"path\":\"\",\"name\":\"x.bin\",\"size\":10}"));
        var id = System.Text.Json.JsonDocument.Parse(await start.Content.ReadAsStringAsync()).RootElement.GetProperty("id").GetString();
        var r1 = await http.PutAsync($"/api/upload/chunk?id={id}&offset=0", new ByteArrayContent(new byte[4]));
        Assert.Equal(200, (int)r1.StatusCode);
        var r2 = await http.PutAsync($"/api/upload/chunk?id={id}&offset=0", new ByteArrayContent(new byte[4]));
        Assert.Equal(409, (int)r2.StatusCode);
        Assert.Contains("\"offset\":4", await r2.Content.ReadAsStringAsync());
        var st = await http.GetStringAsync($"/api/upload/status?id={id}");
        Assert.Contains("\"offset\":4", st);
        var r3 = await http.PutAsync($"/api/upload/chunk?id={id}&offset=4", new ByteArrayContent(new byte[6]));
        Assert.Contains("\"done\":true", await r3.Content.ReadAsStringAsync());
        Assert.Equal(10, new FileInfo(Path.Combine(_shared, "x.bin")).Length);
    }

    [Fact]
    public async Task ReadOnlyFolderRefusesChanges()
    {
        using var c = await SignedIn();
        Assert.Single(await c.ListAsync("r1", ""));
        var up = Path.Combine(_tmp, "u.txt");
        File.WriteAllText(up, "x");
        Assert.Equal(403, (await Assert.ThrowsAsync<PeerException>(() => c.UploadAsync("r1", "", up))).Status);
        Assert.Equal(403, (await Assert.ThrowsAsync<PeerException>(() => c.MkdirAsync("r1", "", "d"))).Status);
        Assert.Equal(403, (await Assert.ThrowsAsync<PeerException>(() => c.DeleteAsync("r1", "keep.txt"))).Status);
        Assert.True(File.Exists(Path.Combine(_ro, "keep.txt")));
    }

    [Fact]
    public async Task ManifestAndDelete()
    {
        using var c = await SignedIn();
        File.WriteAllText(Path.Combine(_shared, ".hidden"), "x");
        var (entries, truncated) = await c.ManifestAsync("r0", "");
        Assert.False(truncated);
        Assert.Equal(["docs", "docs/deep", "docs/deep/Report Final.pdf", "hello.txt"], entries.Select(e => e.Path).OrderBy(x => x, StringComparer.Ordinal));
        Assert.Equal(400, (await Assert.ThrowsAsync<PeerException>(() => c.DeleteAsync("r0", ""))).Status);
        await c.DeleteAsync("r0", "docs");
        Assert.False(Directory.Exists(Path.Combine(_shared, "docs")));
    }

    [Fact]
    public async Task Clipboard()
    {
        using var c = await SignedIn();
        Assert.False((await c.RootsAsync()).Clipboard);
        Assert.Equal(403, (await Assert.ThrowsAsync<PeerException>(() => c.GetClipboardAsync())).Status);
        _server.ClipboardEnabled = true;
        Assert.Equal("server clip", await c.GetClipboardAsync());
        await c.SetClipboardAsync("from client ✓");
        Assert.Equal("from client ✓", _clip);
    }

    [Fact]
    public async Task RefusesEscapes()
    {
        using var c = await SignedIn();
        Assert.Equal(400, (await Assert.ThrowsAsync<PeerException>(() => c.ListAsync("r0", ".."))).Status);
        await Assert.ThrowsAsync<PeerException>(() => c.DownloadAsync("r0", "../secret.txt", Path.Combine(_tmp, "x")));
        var up = Path.Combine(_tmp, "up.txt");
        File.WriteAllText(up, "x");
        await Assert.ThrowsAsync<PeerException>(() => c.UploadAsync("r0", "", up, "../evil.txt"));
        if (!OperatingSystem.IsWindows())
        {
            Directory.CreateSymbolicLink(Path.Combine(_shared, "escape"), _tmp);
            Assert.Equal(403, (await Assert.ThrowsAsync<PeerException>(() => c.ListAsync("r0", "escape"))).Status);
        }
    }

    [Fact]
    public async Task ChangingPinSignsOut()
    {
        using var c = await SignedIn();
        _server.Pin = "5678";
        Assert.Equal(401, (await Assert.ThrowsAsync<PeerException>(() => c.RootsAsync())).Status);
    }

    [Fact]
    public async Task SyncTwoWay()
    {
        using var c = await SignedIn();
        var local = Path.Combine(_tmp, "local");
        Directory.CreateDirectory(Path.Combine(local, "sub"));
        File.WriteAllText(Path.Combine(local, "sub", "mine.txt"), "mine");
        var pair = new SyncPair { LocalPath = local, Root = "r0", RemotePath = "docs", PeerName = "Test PC" };
        var state = Path.Combine(_tmp, "state.json");
        async Task<SyncSummary> Run() { var s = await SyncEngine.RunAsync(pair, c, state); pair.LastSync = DateTime.UtcNow; return s; }

        var s1 = await Run();
        Assert.Equal(1, s1.Uploaded);
        Assert.Equal(1, s1.Downloaded);
        Assert.True(File.Exists(Path.Combine(_shared, "docs", "sub", "mine.txt")));
        Assert.True(File.Exists(Path.Combine(local, "deep", "Report Final.pdf")));
        Assert.Equal("Up to date", (await Run()).ToString());

        // Change remote, delete local, edit both.
        File.WriteAllText(Path.Combine(_shared, "docs", "sub", "mine.txt"), "changed remotely");
        File.SetLastWriteTimeUtc(Path.Combine(_shared, "docs", "sub", "mine.txt"), DateTime.UtcNow.AddMinutes(1));
        File.Delete(Path.Combine(local, "deep", "Report Final.pdf"));
        var s3 = await Run();
        Assert.Equal(1, s3.Downloaded);
        Assert.Equal(1, s3.Deleted);
        Assert.Equal("changed remotely", File.ReadAllText(Path.Combine(local, "sub", "mine.txt")));
        Assert.False(File.Exists(Path.Combine(_shared, "docs", "deep", "Report Final.pdf")));

        File.WriteAllText(Path.Combine(local, "sub", "mine.txt"), "local edit");
        File.SetLastWriteTimeUtc(Path.Combine(local, "sub", "mine.txt"), DateTime.UtcNow.AddMinutes(2));
        File.WriteAllText(Path.Combine(_shared, "docs", "sub", "mine.txt"), "remote edit!");
        File.SetLastWriteTimeUtc(Path.Combine(_shared, "docs", "sub", "mine.txt"), DateTime.UtcNow.AddMinutes(3));
        var s4 = await Run();
        Assert.Equal(1, s4.Conflicts);
        Assert.Equal("local edit", File.ReadAllText(Path.Combine(_shared, "docs", "sub", "mine.txt")));
        var copy = Assert.Single(Directory.GetFiles(Path.Combine(local, "sub"), "mine (conflict*"));
        Assert.Equal("remote edit!", File.ReadAllText(copy));
        var s5 = await Run();
        Assert.Equal(1, s5.Uploaded); // the conflict copy goes across
        Assert.Equal("Up to date", (await Run()).ToString());
    }
}
