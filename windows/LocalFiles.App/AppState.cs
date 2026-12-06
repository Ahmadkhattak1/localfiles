using System.Collections.ObjectModel;
using System.Windows;
using LocalFiles.Core;

namespace LocalFiles.App;

/// App-wide state: settings, the local server, discovery and transfers.
public sealed class AppState : IDisposable
{
    readonly SynchronizationContext? _ui;
    FileServer? _server;

    public Settings Settings { get; } = Settings.Load();
    public Discovery Discovery { get; }
    public TransferManager Transfers { get; }
    public ObservableCollection<PeerInfo> Peers { get; } = [];
    public ObservableCollection<string> Activity { get; } = [];
    public event Action? Changed;
    public string? ServerError { get; private set; }

    public AppState(SynchronizationContext? ui)
    {
        _ui = ui;
        Discovery = new Discovery(Settings.DeviceId);
        Discovery.Changed += () => OnUi(SyncPeers);
        Discovery.Log += m => Log.Write(m);
        Transfers = new TransferManager(Settings, ui);
    }

    void OnUi(Action a) { if (_ui != null) _ui.Post(_ => a(), null); else a(); }
    void Raise() => OnUi(() => Changed?.Invoke());

    void SyncPeers()
    {
        var now = Discovery.Peers;
        foreach (var p in Peers.Where(p => !now.Contains(p)).ToList()) Peers.Remove(p);
        foreach (var p in now.Where(p => !Peers.Contains(p))) Peers.Add(p);
        Changed?.Invoke();
    }

    public void Start()
    {
        Discovery.Start();
        if (Settings.SharingEnabled) StartSharing();
        foreach (var m in Settings.ManualPeers) _ = Discovery.AddManualAsync(m);
    }

    public bool Sharing => _server?.Running ?? false;
    public int? Port => _server?.Port;
    public IReadOnlyList<string> ConnectedClients => _server?.ConnectedClients ?? [];

    List<SharedRoot> Roots()
    {
        var used = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var list = new List<SharedRoot>();
        for (int i = 0; i < Settings.SharedFolders.Count; i++)
        {
            var path = Settings.SharedFolders[i];
            var name = System.IO.Path.GetFileName(System.IO.Path.TrimEndingDirectorySeparator(path));
            if (string.IsNullOrEmpty(name)) name = path; // a drive like C:\
            var unique = name;
            for (int n = 2; !used.Add(unique); n++) unique = $"{name} ({n})";
            list.Add(new SharedRoot($"r{i}", unique, path));
        }
        return list;
    }

    public void StartSharing()
    {
        ServerError = null;
        try
        {
            _server ??= CreateServer();
            var port = _server.Start();
            Discovery.Announce(Settings.DeviceName, port);
            Settings.SharingEnabled = true;
            Settings.Save();
        }
        catch (Exception e)
        {
            ServerError = $"Could not start sharing: {e.Message}";
            Log.Write($"StartSharing failed: {e}");
        }
        Raise();
    }

    FileServer CreateServer()
    {
        var s = new FileServer(Settings.DeviceId, Settings.DeviceName, "windows", Settings.Pin, Roots(), Settings.AllowUploads);
        s.Activity += m => OnUi(() =>
        {
            Log.Write(m);
            Activity.Insert(0, $"{DateTime.Now:HH:mm}  {m}");
            while (Activity.Count > 100) Activity.RemoveAt(Activity.Count - 1);
            Changed?.Invoke();
        });
        return s;
    }

    public void StopSharing()
    {
        Discovery.StopAnnouncing();
        _server?.Stop();
        _server = null;
        Settings.SharingEnabled = false;
        Settings.Save();
        Raise();
    }

    public void SetDeviceName(string name)
    {
        Settings.DeviceName = name.Trim();
        Settings.Save();
        if (_server != null)
        {
            _server.DeviceName = Settings.DeviceName;
            Discovery.Announce(Settings.DeviceName, _server.Port);
        }
        Raise();
    }

    public void SetPin(string pin)
    {
        Settings.Pin = pin;
        Settings.Save();
        if (_server != null) _server.Pin = pin;
        Raise();
    }

    public void SetAllowUploads(bool v)
    {
        Settings.AllowUploads = v;
        Settings.Save();
        if (_server != null) _server.AllowUploads = v;
        Raise();
    }

    public void SetSharedFolders(List<string> folders)
    {
        Settings.SharedFolders = folders;
        Settings.Save();
        if (_server != null) _server.Roots = Roots();
        Raise();
    }

    public async Task<PeerInfo?> AddManualPeerAsync(string address)
    {
        var info = await Discovery.AddManualAsync(address);
        if (info != null && !Settings.ManualPeers.Contains(address.Trim()))
        {
            Settings.ManualPeers.Add(address.Trim());
            Settings.Save();
        }
        return info;
    }

    public void ForgetManualPeer(PeerInfo p)
    {
        Settings.ManualPeers.RemoveAll(a => a == p.Address || a == p.Host);
        Settings.Save();
        Discovery.Remove(p.Id);
    }

    public void Dispose()
    {
        try { _server?.Stop(); } catch { }
        try { Discovery.Dispose(); } catch { }
    }

    public static void ShowError(Window? owner, string message) =>
        MessageBox.Show(owner!, message, "LocalFiles", MessageBoxButton.OK, MessageBoxImage.Warning);
}
