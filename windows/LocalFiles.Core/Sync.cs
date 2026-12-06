using System.Text.Json;

namespace LocalFiles.Core;

/// A local folder kept in step with a folder on another device (docs/PROTOCOL.md section 9).
public sealed class SyncPair
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N")[..12];
    public string LocalPath { get; set; } = "";
    public string PeerId { get; set; } = "";
    public string PeerName { get; set; } = "";
    public string Root { get; set; } = "";
    public string RootName { get; set; } = "";
    public string RemotePath { get; set; } = "";
    public bool Enabled { get; set; } = true;
    public DateTime? LastSync { get; set; }
    public string? LastResult { get; set; }
}

public sealed record SyncSummary(int Uploaded, int Downloaded, int Deleted, int Conflicts, int Failed)
{
    public override string ToString()
    {
        var parts = new List<string>();
        if (Uploaded > 0) parts.Add($"{Uploaded} sent");
        if (Downloaded > 0) parts.Add($"{Downloaded} received");
        if (Deleted > 0) parts.Add($"{Deleted} deleted");
        if (Conflicts > 0) parts.Add($"{Conflicts} conflict copies");
        if (Failed > 0) parts.Add($"{Failed} failed");
        return parts.Count == 0 ? "Up to date" : string.Join(", ", parts);
    }
}

public static class SyncEngine
{
    public sealed class Snap
    {
        public bool Dir { get; set; }
        public long Size { get; set; }
        public long MTime { get; set; }
    }

    public sealed class StateEntry
    {
        public Snap Local { get; set; } = new();
        public Snap Remote { get; set; } = new();
    }

    static Snap Of(RemoteEntry e) => new() { Dir = e.IsDir, Size = e.IsDir ? 0 : e.Size, MTime = e.MTime ?? 0 };

    static bool Same(Snap a, Snap b) => a.Dir == b.Dir && (a.Dir || (a.Size == b.Size && Math.Abs(a.MTime - b.MTime) <= 2000));

    static bool Skip(string name) =>
        name.StartsWith('.') || name.EndsWith(".lfpart", StringComparison.OrdinalIgnoreCase) ||
        name.EndsWith(".lfpart.etag", StringComparison.OrdinalIgnoreCase) || name.Equals("node_modules", StringComparison.OrdinalIgnoreCase) ||
        name.Equals("desktop.ini", StringComparison.OrdinalIgnoreCase) || name.Equals("Thumbs.db", StringComparison.OrdinalIgnoreCase);

    public static Dictionary<string, Snap> ScanLocal(string root)
    {
        var map = new Dictionary<string, Snap>(StringComparer.Ordinal);
        var queue = new Queue<DirectoryInfo>([new DirectoryInfo(root)]);
        var opts = new EnumerationOptions { IgnoreInaccessible = true, AttributesToSkip = 0 };
        while (queue.Count > 0)
        {
            foreach (var i in queue.Dequeue().EnumerateFileSystemInfos("*", opts))
            {
                if (Skip(i.Name)) continue;
                var rel = Path.GetRelativePath(root, i.FullName).Replace('\\', '/');
                if (i is DirectoryInfo d)
                {
                    if (d.LinkTarget != null) continue;
                    map[rel] = new Snap { Dir = true };
                    queue.Enqueue(d);
                }
                else if (i is FileInfo f)
                    map[rel] = new Snap { Size = f.Length, MTime = new DateTimeOffset(f.LastWriteTimeUtc).ToUnixTimeMilliseconds() };
            }
        }
        return map;
    }

    static Dictionary<string, StateEntry> LoadState(string path)
    {
        try { if (File.Exists(path)) return JsonSerializer.Deserialize<Dictionary<string, StateEntry>>(File.ReadAllText(path)) ?? []; }
        catch { }
        return [];
    }

    static void SaveState(string path, Dictionary<string, StateEntry> state)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var tmp = path + ".tmp";
        File.WriteAllText(tmp, JsonSerializer.Serialize(state));
        File.Move(tmp, path, true);
    }

    static string Local(string root, string rel) => Path.Combine(root, rel.Replace('/', Path.DirectorySeparatorChar));
    static string Parent(string rel) => rel.Contains('/') ? rel[..rel.LastIndexOf('/')] : "";
    static string NameOf(string rel) => rel.Contains('/') ? rel[(rel.LastIndexOf('/') + 1)..] : rel;
    static bool Under(string dir, string path) => path.StartsWith(dir + "/", StringComparison.Ordinal);

    public static string ConflictName(string name, string device, DateTime when)
    {
        var ext = Path.GetExtension(name);
        var stem = Path.GetFileNameWithoutExtension(name);
        foreach (var c in Path.GetInvalidFileNameChars().Concat(['/', '\\', ':'])) device = device.Replace(c, '-');
        return $"{stem} (conflict {device} {when:yyyy-MM-dd HHmm}){ext}";
    }

    enum Act { None, Upload, Download, DeleteLocal, DeleteRemote, Conflict, MkLocal, MkRemote }

    /// Runs one sync pass. statePath holds what both sides looked like when they last matched.
    public static async Task<SyncSummary> RunAsync(SyncPair pair, PeerClient client, string statePath,
        Func<string, bool>? recycle = null, Action<string>? log = null, CancellationToken ct = default)
    {
        if (!Directory.Exists(pair.LocalPath)) throw new DirectoryNotFoundException($"Local folder {pair.LocalPath} is missing");
        var (manifest, truncated) = await client.ManifestAsync(pair.Root, pair.RemotePath, ct);
        if (truncated) throw new InvalidOperationException("That folder has too many files to sync (over 100,000)");
        var remote = new Dictionary<string, Snap>(StringComparer.Ordinal);
        var prefix = pair.RemotePath.Trim('/');
        foreach (var e in manifest)
        {
            var rel = prefix.Length == 0 ? e.Path : e.Path.StartsWith(prefix + "/") ? e.Path[(prefix.Length + 1)..] : null;
            if (rel == null || rel.Split('/').Any(Skip)) continue;
            remote[rel] = Of(e);
        }
        var local = ScanLocal(pair.LocalPath);
        var state = LoadState(statePath);
        bool first = state.Count == 0 && pair.LastSync == null;

        var acts = new Dictionary<string, Act>(StringComparer.Ordinal);
        foreach (var rel in local.Keys.Union(remote.Keys).Union(state.Keys))
        {
            local.TryGetValue(rel, out var L); remote.TryGetValue(rel, out var R); state.TryGetValue(rel, out var S);
            Act a;
            if (L != null && R != null)
            {
                if (Same(L, R)) a = Act.None;
                else if (L.Dir != R.Dir) a = Act.None; // a file on one side and a folder on the other: leave it for the user
                else if (S == null) a = Act.Conflict;
                else
                {
                    bool lc = !Same(L, S.Local), rc = !Same(R, S.Remote);
                    a = lc && rc ? Act.Conflict : lc ? Act.Upload : rc ? Act.Download : Act.None;
                }
            }
            else if (L != null)
                a = S != null && !first && Same(L, S.Local) ? Act.DeleteLocal : L.Dir ? Act.MkRemote : Act.Upload;
            else if (R != null)
                a = S != null && !first && Same(R, S.Remote) ? Act.DeleteRemote : R.Dir ? Act.MkLocal : Act.Download;
            else a = Act.None;
            acts[rel] = a;
        }
        // Only delete a folder if everything under it is being deleted too.
        foreach (var rel in acts.Keys.ToList())
        {
            var a = acts[rel];
            if (a != Act.DeleteLocal && a != Act.DeleteRemote) continue;
            bool isDir = (a == Act.DeleteLocal ? local[rel] : remote[rel]).Dir;
            if (!isDir) continue;
            if (acts.Any(kv => Under(rel, kv.Key) && kv.Value != a && (local.ContainsKey(kv.Key) || remote.ContainsKey(kv.Key))))
                acts[rel] = a == Act.DeleteLocal ? Act.MkRemote : Act.MkLocal;
        }

        int up = 0, down = 0, del = 0, conf = 0, failed = 0;
        void Record(string rel, Snap l, Snap r) => state[rel] = new StateEntry { Local = l, Remote = r };
        Snap LocalSnap(string rel)
        {
            var p = Local(pair.LocalPath, rel);
            if (Directory.Exists(p)) return new Snap { Dir = true };
            var f = new FileInfo(p);
            return new Snap { Size = f.Length, MTime = new DateTimeOffset(f.LastWriteTimeUtc).ToUnixTimeMilliseconds() };
        }
        string RemoteRel(string rel) => Format.JoinRel(prefix, rel);
        var madeRemote = new HashSet<string>(remote.Where(kv => kv.Value.Dir).Select(kv => kv.Key)) { "" };
        async Task EnsureRemoteDir(string rel)
        {
            if (madeRemote.Contains(rel)) return;
            await EnsureRemoteDir(Parent(rel));
            try { await client.MkdirAsync(pair.Root, RemoteRel(Parent(rel)), NameOf(rel), ct); }
            catch (PeerException e) when (e.Status == 409) { }
            madeRemote.Add(rel);
        }

        // Folders first (shallow to deep), then files, then deletions (deep to shallow).
        var order = acts.Where(kv => kv.Value != Act.None).OrderBy(kv => kv.Value is Act.DeleteLocal or Act.DeleteRemote ? 2 : kv.Value is Act.MkLocal or Act.MkRemote ? 0 : 1)
            .ThenBy(kv => kv.Value is Act.DeleteLocal or Act.DeleteRemote ? -kv.Key.Count(c => c == '/') : kv.Key.Count(c => c == '/'))
            .ThenBy(kv => kv.Key, StringComparer.Ordinal).ToList();
        foreach (var rel in acts.Where(kv => kv.Value == Act.None).Select(kv => kv.Key))
        {
            if (local.TryGetValue(rel, out var L) && remote.TryGetValue(rel, out var R) && Same(L, R)) Record(rel, L, R);
            else if (!local.ContainsKey(rel) && !remote.ContainsKey(rel)) state.Remove(rel);
        }
        foreach (var (rel, a) in order)
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                switch (a)
                {
                    case Act.MkLocal:
                        Directory.CreateDirectory(Local(pair.LocalPath, rel));
                        Record(rel, new Snap { Dir = true }, new Snap { Dir = true });
                        break;
                    case Act.MkRemote:
                        await EnsureRemoteDir(rel);
                        Record(rel, new Snap { Dir = true }, new Snap { Dir = true });
                        break;
                    case Act.Upload:
                        await EnsureRemoteDir(Parent(rel));
                        log?.Invoke($"Sending {rel}");
                        await client.UploadAsync(pair.Root, RemoteRel(Parent(rel)), Local(pair.LocalPath, rel), NameOf(rel), null, ct, overwrite: true);
                        var ls = LocalSnap(rel);
                        Record(rel, ls, new Snap { Size = ls.Size, MTime = ls.MTime });
                        up++;
                        break;
                    case Act.Download:
                        log?.Invoke($"Receiving {rel}");
                        await client.DownloadAsync(pair.Root, RemoteRel(rel), Local(pair.LocalPath, rel), null, ct);
                        SetMTime(Local(pair.LocalPath, rel), remote[rel].MTime);
                        Record(rel, LocalSnap(rel), remote[rel]);
                        down++;
                        break;
                    case Act.Conflict:
                        {
                            var copy = Format.JoinRel(Parent(rel), ConflictName(NameOf(rel), pair.PeerName, DateTime.Now));
                            log?.Invoke($"Conflict on {rel}: keeping both");
                            await client.DownloadAsync(pair.Root, RemoteRel(rel), Local(pair.LocalPath, copy), null, ct);
                            SetMTime(Local(pair.LocalPath, copy), remote[rel].MTime);
                            await client.UploadAsync(pair.Root, RemoteRel(Parent(rel)), Local(pair.LocalPath, rel), NameOf(rel), null, ct, overwrite: true);
                            var cs = LocalSnap(rel);
                            Record(rel, cs, new Snap { Size = cs.Size, MTime = cs.MTime });
                            conf++;
                            break;
                        }
                    case Act.DeleteLocal:
                        {
                            var p = Local(pair.LocalPath, rel);
                            log?.Invoke($"Deleting {rel} here");
                            if (!(recycle?.Invoke(p) ?? false))
                            {
                                if (Directory.Exists(p)) Directory.Delete(p, true); else if (File.Exists(p)) File.Delete(p);
                            }
                            foreach (var k in state.Keys.Where(k => k == rel || Under(rel, k)).ToList()) state.Remove(k);
                            del++;
                            break;
                        }
                    case Act.DeleteRemote:
                        log?.Invoke($"Deleting {rel} on {pair.PeerName}");
                        try { await client.DeleteAsync(pair.Root, RemoteRel(rel), ct); }
                        catch (PeerException e) when (e.Status == 404) { }
                        foreach (var k in state.Keys.Where(k => k == rel || Under(rel, k)).ToList()) state.Remove(k);
                        del++;
                        break;
                }
            }
            catch (OperationCanceledException) { SaveState(statePath, state); throw; }
            catch (PeerException e) when (e.Status is 401 or 495 or 0 && e.Message.StartsWith("Can't reach")) { SaveState(statePath, state); throw; }
            catch (Exception e)
            {
                failed++;
                log?.Invoke($"Couldn't sync {rel}: {e.Message}");
            }
            // Deleted parents make entries under them moot.
            if (a is Act.DeleteLocal or Act.DeleteRemote) { }
        }
        SaveState(statePath, state);
        return new SyncSummary(up, down, del, conf, failed);
    }

    static void SetMTime(string path, long ms)
    {
        if (ms <= 0) return;
        try { File.SetLastWriteTimeUtc(path, DateTimeOffset.FromUnixTimeMilliseconds(ms).UtcDateTime); } catch { }
    }
}
