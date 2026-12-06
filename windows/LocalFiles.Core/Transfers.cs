using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace LocalFiles.Core;

public enum TransferState { Running, Done, Failed, Cancelled }

/// One download or upload, observable by the UI.
public sealed class Transfer : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;
    void On([CallerMemberName] string? n = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(n));

    public required string Name { get; init; }
    public required bool IsDownload { get; init; }
    public required string PeerName { get; init; }
    public string? LocalPath { get; set; }
    public CancellationTokenSource Cts { get; } = new();

    long _done, _total = -1;
    TransferState _state = TransferState.Running;
    string? _error;

    public long Done { get => _done; set { _done = value; On(); On(nameof(Percent)); On(nameof(StatusText)); } }
    public long Total { get => _total; set { _total = value; On(); On(nameof(Percent)); On(nameof(StatusText)); On(nameof(Indeterminate)); } }
    public TransferState State { get => _state; set { _state = value; On(); On(nameof(StatusText)); On(nameof(IsRunning)); On(nameof(CanOpen)); } }
    public string? Error { get => _error; set { _error = value; On(); On(nameof(StatusText)); } }

    public bool IsRunning => State == TransferState.Running;
    public bool CanOpen => State == TransferState.Done && IsDownload && LocalPath != null;
    public bool Indeterminate => Total <= 0;
    public double Percent => Total > 0 ? 100.0 * Done / Total : 0;
    public string Title => $"{(IsDownload ? "From" : "To")} {PeerName}: {Name}";
    public string StatusText => State switch
    {
        TransferState.Running => Total > 0 ? $"{Format.Bytes(Done)} of {Format.Bytes(Total)}" : Format.Bytes(Done),
        TransferState.Done => IsDownload ? $"Saved to {LocalPath}" : $"Sent · {Format.Bytes(Done)}",
        TransferState.Failed => $"Failed: {Error}",
        _ => "Cancelled",
    };

    public void Report(long done, long total) { Done = done; Total = total; }
}

/// Runs transfers and keeps the list the UI shows.
public sealed class TransferManager(Settings settings, SynchronizationContext? ui)
{
    public ObservableCollection<Transfer> Items { get; } = [];
    /// At most 4 files move at once (docs/PROTOCOL.md section 7).
    readonly SemaphoreSlim _slots = new(4, 4);

    async Task Slot(Func<Task> job, CancellationToken ct)
    {
        await _slots.WaitAsync(ct);
        try { await job(); } finally { _slots.Release(); }
    }

    void OnUi(Action a) { if (ui != null) ui.Post(_ => a(), null); else a(); }

    Transfer New(string name, bool download, string peer, string? local)
    {
        var t = new Transfer { Name = name, IsDownload = download, PeerName = peer, LocalPath = local };
        OnUi(() => Items.Insert(0, t));
        return t;
    }

    IProgress<(long, long)> ProgressFor(Transfer t, long offset = 0, long? total = null) =>
        new Progress<(long done, long total)>(p => t.Report(offset + p.done, total ?? p.total));

    static async Task Run(Transfer t, Func<Task> job)
    {
        try
        {
            await job();
            t.State = TransferState.Done;
        }
        catch (OperationCanceledException) { t.State = TransferState.Cancelled; }
        catch (Exception e)
        {
            t.Error = e.Message;
            t.State = t.Cts.IsCancellationRequested ? TransferState.Cancelled : TransferState.Failed;
        }
    }

    public void ClearFinished() => OnUi(() =>
    {
        foreach (var t in Items.Where(t => !t.IsRunning).ToList()) Items.Remove(t);
    });

    public static string FreeLocalPath(string dir, string name) => FileServer.FreeName(dir, name);

    /// Downloads a remote file or a whole folder into the downloads folder.
    public async Task<Transfer> DownloadAsync(PeerClient c, string root, RemoteEntry e)
    {
        var dir = settings.DownloadsPath;
        Directory.CreateDirectory(dir);
        var dest = FreeLocalPath(dir, e.Name);
        var t = New(e.IsDir ? e.Name + "/" : e.Name, true, c.Peer.Name, dest);
        await Run(t, async () =>
        {
            if (!e.IsDir)
            {
                await Slot(() => c.DownloadAsync(root, e.Path, dest, ProgressFor(t), t.Cts.Token), t.Cts.Token);
                return;
            }
            var files = new List<RemoteEntry>();
            var queue = new Queue<string>([e.Path]);
            while (queue.Count > 0)
            {
                var d = queue.Dequeue();
                Directory.CreateDirectory(Path.Combine(dest, RelUnder(e.Path, d)));
                foreach (var x in await c.ListAsync(root, d, t.Cts.Token))
                    if (x.IsDir) queue.Enqueue(x.Path); else files.Add(x);
            }
            long total = files.Sum(f => f.Size);
            var agg = new Aggregate(t, total);
            await Task.WhenAll(files.Select(f => Slot(() =>
                c.DownloadAsync(root, f.Path, Path.Combine(dest, RelUnder(e.Path, f.Path)), agg.For(f.Path), t.Cts.Token), t.Cts.Token)));
            t.Report(total, total);
        });
        return t;
    }

    /// Adds up progress from several files moving at once.
    sealed class Aggregate(Transfer t, long total)
    {
        readonly Dictionary<string, long> _parts = [];
        public IProgress<(long, long)> For(string key) => new Progress<(long done, long total)>(p =>
        {
            long sum;
            lock (_parts) { _parts[key] = p.done; sum = _parts.Values.Sum(); }
            t.Report(sum, total);
        });
    }

    static string RelUnder(string basePath, string full)
    {
        var rest = full.Length > basePath.Length ? full[(basePath.Length + 1)..] : "";
        return rest.Replace('/', Path.DirectorySeparatorChar);
    }

    /// Uploads local files and folders into a remote folder.
    public Task<Transfer[]> UploadAsync(PeerClient c, string root, string remoteDir, IEnumerable<string> paths) =>
        Task.WhenAll(paths.Select(p => Directory.Exists(p) ? UploadFolderAsync(c, root, remoteDir, p) : UploadFileAsync(c, root, remoteDir, p)));

    async Task<Transfer> UploadFileAsync(PeerClient c, string root, string remoteDir, string path)
    {
        var t = New(Path.GetFileName(path), false, c.Peer.Name, path);
        await Run(t, () => Slot(() => c.UploadAsync(root, remoteDir, path, null, ProgressFor(t), t.Cts.Token), t.Cts.Token));
        return t;
    }

    async Task<Transfer> UploadFolderAsync(PeerClient c, string root, string remoteDir, string localDir)
    {
        var name = Path.GetFileName(Path.TrimEndingDirectorySeparator(localDir));
        var t = New(name + "/", false, c.Peer.Name, localDir);
        await Run(t, async () =>
        {
            string top = "";
            for (int i = 0; ; i++)
            {
                try { top = await c.MkdirAsync(root, remoteDir, i == 0 ? name : $"{name} ({i})"); break; }
                catch (PeerException ex) when (ex.Status == 409 && i < 100) { }
            }
            var files = Directory.EnumerateFiles(localDir, "*", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true }).ToList();
            long total = files.Sum(f => new FileInfo(f).Length);
            var agg = new Aggregate(t, total);
            var made = new HashSet<string>();
            var jobs = new List<Task>();
            foreach (var f in files)
            {
                var relDir = Path.GetRelativePath(localDir, Path.GetDirectoryName(f)!);
                var remote = top;
                if (relDir != ".")
                {
                    foreach (var part in relDir.Split(Path.DirectorySeparatorChar))
                    {
                        var next = Format.JoinRel(remote, part);
                        if (made.Add(next))
                        {
                            try { await c.MkdirAsync(root, remote, part); } catch (PeerException ex) when (ex.Status == 409) { }
                        }
                        remote = next;
                    }
                }
                var dir = remote;
                jobs.Add(Slot(() => c.UploadAsync(root, dir, f, null, agg.For(f), t.Cts.Token), t.Cts.Token));
            }
            await Task.WhenAll(jobs);
            t.Report(total, total);
        });
        return t;
    }
}
