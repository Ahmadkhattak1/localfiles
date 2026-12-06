using LocalFiles.Core;
using Xunit;

public sealed class ServerTests : IDisposable
{
    readonly string _tmp, _shared;
    readonly FileServer _server;
    readonly PeerInfo _peer;

    public ServerTests()
    {
        _tmp = Directory.CreateTempSubdirectory("lf").FullName;
        _shared = Path.Combine(_tmp, "shared");
        Directory.CreateDirectory(Path.Combine(_shared, "docs", "deep"));
        File.WriteAllText(Path.Combine(_shared, "hello.txt"), "hello world");
        File.WriteAllBytes(Path.Combine(_shared, "docs", "deep", "Report Final.pdf"), Enumerable.Repeat((byte)7, 300_000).ToArray());
        File.WriteAllText(Path.Combine(_tmp, "secret.txt"), "nope");
        _server = new FileServer("dev-1", "Test PC", "windows", "1234", [new SharedRoot("r0", "Shared", _shared)]);
        var port = _server.Start(0);
        _peer = new PeerInfo("dev-1", "Test PC", "windows", "127.0.0.1", port);
    }

    public void Dispose()
    {
        _server.Stop();
        try { Directory.Delete(_tmp, true); } catch { }
    }

    [Fact]
    public async Task ProbeReturnsInfo()
    {
        var info = await PeerClient.ProbeAsync("127.0.0.1", _peer.Port);
        Assert.Equal("Test PC", info?.Name);
        Assert.Equal("dev-1", info?.Id);
    }

    [Fact]
    public async Task RequiresPin()
    {
        using var c = new PeerClient(_peer, "Mac");
        var e = await Assert.ThrowsAsync<PeerException>(() => c.RootsAsync());
        Assert.Equal(401, e.Status);
        e = await Assert.ThrowsAsync<PeerException>(() => c.LoginAsync("0000"));
        Assert.Equal(401, e.Status);
        await c.LoginAsync("1234");
        var r = await c.RootsAsync();
        Assert.Equal("Shared", Assert.Single(r.Roots).Name);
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
        using var c = new PeerClient(_peer, "Mac");
        await c.LoginAsync("1234");
        var top = await c.ListAsync("r0", "");
        Assert.Equal(new[] { "docs", "hello.txt" }, top.Select(e => e.Name).OrderBy(x => x));
        var deep = Assert.Single(await c.ListAsync("r0", "docs/deep"));
        Assert.Equal("docs/deep/Report Final.pdf", deep.Path);
        Assert.Equal(300_000, deep.Size);

        var s = await c.SearchAsync("r0", "", "report");
        Assert.Equal("docs/deep/Report Final.pdf", Assert.Single(s.Results).Path);

        var dest = Path.Combine(_tmp, "out", "r.pdf");
        await c.DownloadAsync("r0", "docs/deep/Report Final.pdf", dest);
        Assert.Equal(300_000, new FileInfo(dest).Length);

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
    public async Task RefusesEscapes()
    {
        using var c = new PeerClient(_peer, "Mac");
        await c.LoginAsync("1234");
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
        using var c = new PeerClient(_peer, "Mac");
        await c.LoginAsync("1234");
        _server.Pin = "5678";
        Assert.Equal(401, (await Assert.ThrowsAsync<PeerException>(() => c.RootsAsync())).Status);
    }
}
