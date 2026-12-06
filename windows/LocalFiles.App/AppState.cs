using System.Collections.ObjectModel;
using System.Security.Cryptography.X509Certificates;
using System.Windows;
using LocalFiles.Core;

namespace LocalFiles.App;

/// App-wide state: settings, the local server, discovery, transfers and folder sync.
public sealed class AppState : IDisposable
{
    readonly SynchronizationContext? _ui;
    FileServer? _server;
    X509Certificate2? _cert;
    readonly Dictionary<string, PeerClient> _links = [];
    readonly SemaphoreSlim _syncLock = new(1, 1);
    readonly SemaphoreSlim _linkLock = new(1, 1);
    readonly Dictionary<string, bool> _peerClipboard = [];
    readonly Dictionary<string, string> _linkErrors = [];
    readonly Dictionary<string, int> _browsing = [];
    Timer? _syncTimer, _linkTimer;
    string _connectedSig = "";
    volatile string? _lastClip;

    public Settings Settings { get; } = Settings.Load();
    public Discovery Discovery { get; }
    public TransferManager Transfers { get; }
    public ObservableCollection<PeerInfo> Peers { get; } = [];
    public ObservableCollection<string> Activity { get; } = [];
    public event Action? Changed;
    public string? ServerError { get; private set; }
    public bool Syncing { get; private set; }

    public AppState(SynchronizationContext? ui)
    {
        _ui = ui;
        Discovery = new Discovery(Settings.DeviceId);
        Discovery.Changed += () => OnUi(() => { SyncPeers(); _ = MaintainLinksAsync(); });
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

    public X509Certificate2 Certificate => _cert ??= Identity.LoadOrCreate(Settings.CertPath, Settings.DeviceId);

    public void Start()
    {
        Discovery.Start();
        if (Settings.SharingEnabled) StartSharing();
        foreach (var m in Settings.ManualPeers) _ = Discovery.AddManualAsync(m);
        _syncTimer = new Timer(_ => OnUi(() => _ = SyncAllAsync()), null, TimeSpan.FromSeconds(10), TimeSpan.FromSeconds(30));
        _linkTimer = new Timer(_ => OnUi(() => _ = MaintainLinksAsync()), null, TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(15));
    }

    public bool Sharing => _server?.Running ?? false;
    public int? Port => _server?.Port;
    public string? Fingerprint => _server?.Fingerprint;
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
            list.Add(new SharedRoot($"r{i}", unique, path, IsReadOnly(path)));
        }
        return list;
    }

    public bool IsReadOnly(string folder) => Settings.ReadOnlyFolders.Contains(folder, StringComparer.OrdinalIgnoreCase);

    public void StartSharing()
    {
        ServerError = null;
        try
        {
            _server ??= CreateServer();
            var port = _server.Start();
            Discovery.Announce(Settings.DeviceName, port, _server.Fingerprint);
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
        var s = new FileServer(Settings.DeviceId, Settings.DeviceName, "windows", Settings.Pin, Roots(), Certificate)
        {
            TrustedDevices = Settings.TrustedDevices,
            ClipboardEnabled = Settings.ClipboardEnabled,
            ClipboardRead = ClipboardText.Read,
            ClipboardWrite = text => { _lastClip = text; return ClipboardText.Write(text); },
            Thumbnailer = ShellThumbnails.Jpeg,
            Recycle = RecycleBin.Send,
        };
        s.Activity += m => OnUi(() =>
        {
            Log.Write(m);
            Activity.Insert(0, $"{DateTime.Now:HH:mm}  {m}");
            while (Activity.Count > 100) Activity.RemoveAt(Activity.Count - 1);
            Changed?.Invoke();
        });
        s.TrustedChanged += () => OnUi(() =>
        {
            Settings.TrustedDevices = s.TrustedDevices.ToList();
            Settings.Save();
            Changed?.Invoke();
        });
        return s;
    }

    public IReadOnlyList<TrustedDevice> TrustedDevices => _server?.TrustedDevices ?? Settings.TrustedDevices;

    public void RemoveTrusted(string clientId)
    {
        if (_server != null) _server.RemoveTrusted(clientId);
        Settings.TrustedDevices.RemoveAll(t => t.ClientId == clientId);
        Settings.Save();
        Raise();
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
            Discovery.Announce(Settings.DeviceName, _server.Port, _server.Fingerprint);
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

    public void SetClipboardEnabled(bool v)
    {
        Settings.ClipboardEnabled = v;
        Settings.Save();
        if (_server != null) _server.ClipboardEnabled = v;
        Raise();
    }

    public void SetSharedFolders(List<string> folders)
    {
        Settings.SharedFolders = folders;
        Settings.ReadOnlyFolders.RemoveAll(f => !folders.Contains(f, StringComparer.OrdinalIgnoreCase));
        Settings.Save();
        if (_server != null) _server.Roots = Roots();
        Raise();
    }

    public void SetReadOnly(string folder, bool readOnly)
    {
        Settings.ReadOnlyFolders.RemoveAll(f => string.Equals(f, folder, StringComparison.OrdinalIgnoreCase));
        if (readOnly) Settings.ReadOnlyFolders.Add(folder);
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

    public bool IsTrustedBy(PeerInfo p) => Settings.SavedPeers.ContainsKey(p.Id);

    public void ForgetSavedPeer(string peerId)
    {
        Settings.SavedPeers.Remove(peerId);
        Settings.Save();
        lock (_links) { if (_links.Remove(peerId, out var c)) c.Dispose(); }
        Raise();
    }

    /// Signs in to a device: silently with the saved device key, else (when owner is set) by asking for the PIN.
    /// Returns null if the user cancelled or the device can't be reached.
    public async Task<PeerClient?> ConnectAsync(PeerInfo peer, Window? owner)
    {
        Settings.SavedPeers.TryGetValue(peer.Id, out var saved);
        var client = new PeerClient(peer, Settings.DeviceName, Settings.DeviceId, saved?.Fingerprint);
        string? error = null;
        if (saved != null)
        {
            try
            {
                await client.LoginWithDeviceKeyAsync(saved.DeviceKey);
                return client;
            }
            catch (PeerException ex) when (ex.Status == 401)
            {
                Settings.SavedPeers.Remove(peer.Id);
                Settings.Save();
                error = $"{peer.Name} doesn't remember this PC any more. Enter its PIN.";
            }
            catch (PeerException ex) when (ex.Status == 495)
            {
                client.Dispose();
                if (owner == null) return null;
                var answer = MessageBox.Show(owner,
                    $"{peer.Name} is presenting a different identity than before.\n\nThis happens if LocalFiles was reinstalled there. It could also mean another device is pretending to be it.\n\nForget the old identity and sign in with the PIN?",
                    "LocalFiles", MessageBoxButton.YesNo, MessageBoxImage.Warning);
                if (answer != MessageBoxResult.Yes) return null;
                ForgetSavedPeer(peer.Id);
                client = new PeerClient(peer, Settings.DeviceName, Settings.DeviceId);
            }
            catch (Exception ex)
            {
                client.Dispose();
                if (owner != null) ShowError(owner, ex.Message);
                return null;
            }
        }
        if (owner == null) { client.Dispose(); return null; }
        while (client.Token == null)
        {
            var dlg = new PinDialog(peer.Name, error) { Owner = owner };
            if (dlg.ShowDialog() != true) { client.Dispose(); return null; }
            try
            {
                var key = await client.LoginAsync(dlg.Pin, dlg.Remember);
                if (dlg.Remember && key != null && client.Fingerprint != null)
                {
                    Settings.SavedPeers[peer.Id] = new SavedPeer { Fingerprint = client.Fingerprint, DeviceKey = key, Name = peer.Name };
                    Settings.Save();
                    Raise();
                }
            }
            catch (PeerException ex) { error = ex.Message; }
            catch (Exception ex) { error = $"Could not reach {peer.Name}: {ex.Message}"; }
        }
        return client;
    }

    // ---- connections ---------------------------------------------------------
    // The app stays signed in to every trusted device on the network. That keeps the
    // "Connected" status honest (a check-in every 15 s) and lets the clipboard go across instantly.

    public bool IsConnectedTo(string peerId)
    {
        lock (_links) if (_links.ContainsKey(peerId)) return true;
        lock (_browsing) return _browsing.ContainsKey(peerId);
    }

    public string? LinkError(string peerId)
    {
        if (IsConnectedTo(peerId)) return null;
        lock (_linkErrors) return _linkErrors.GetValueOrDefault(peerId);
    }

    public bool IsConnectedFrom(string peerId) =>
        _server?.ActiveClients().Any(c => c.ClientId == peerId) ?? false;

    /// Devices signed in to this PC right now that aren't in the device list (e.g. an iPhone with sharing off).
    public IReadOnlyList<ActiveClient> IncomingOnly =>
        (_server?.ActiveClients() ?? []).Where(c => !Peers.Any(p => p.Id == c.ClientId)).ToList();

    public void BeginBrowsing(string peerId)
    {
        lock (_browsing) _browsing[peerId] = _browsing.GetValueOrDefault(peerId) + 1;
        CheckConnectedChanged();
    }

    public void EndBrowsing(string peerId)
    {
        lock (_browsing)
            if (_browsing.TryGetValue(peerId, out var n)) { if (n <= 1) _browsing.Remove(peerId); else _browsing[peerId] = n - 1; }
        CheckConnectedChanged();
    }

    void CheckConnectedChanged()
    {
        var sig = string.Join(",", Peers.Select(p => $"{p.Id}:{IsConnectedTo(p.Id)}:{IsConnectedFrom(p.Id)}:{LinkError(p.Id)}"))
                  + "|" + string.Join(",", IncomingOnly.Select(c => c.ClientId + c.Name));
        if (sig == _connectedSig) return;
        _connectedSig = sig;
        Raise();
    }

    async Task MaintainLinksAsync()
    {
        if (!await _linkLock.WaitAsync(0)) return;
        try
        {
            var peers = Discovery.Peers.Where(p => Settings.SavedPeers.ContainsKey(p.Id)).ToList();
            List<string> stale;
            lock (_links) stale = _links.Keys.Where(id => !peers.Any(p => p.Id == id)).ToList();
            foreach (var id in stale) DropLink(id);
            foreach (var peer in peers)
            {
                PeerClient? c;
                lock (_links) _links.TryGetValue(peer.Id, out c);
                try
                {
                    if (c == null || c.Peer.Host != peer.Host || c.Peer.Port != peer.Port)
                    {
                        if (c != null) DropLink(peer.Id);
                        c = await ConnectAsync(peer, null);
                        if (c == null) { lock (_linkErrors) _linkErrors[peer.Id] = "Can't sign in: open it once and enter its PIN"; continue; }
                        lock (_links) _links[peer.Id] = c;
                    }
                    var (_, clip) = await c.RootsAsync(); // also the check-in
                    lock (_peerClipboard) _peerClipboard[peer.Id] = clip;
                    lock (_linkErrors) _linkErrors.Remove(peer.Id);
                }
                catch (Exception e)
                {
                    Log.Write($"Link to {peer.Name}: {e.Message}");
                    DropLink(peer.Id); // signs in again next round
                    lock (_linkErrors) _linkErrors[peer.Id] = "Can't connect: check that it's on and its firewall allows LocalFiles";
                }
            }
        }
        finally
        {
            _linkLock.Release();
            CheckConnectedChanged();
        }
    }

    void DropLink(string peerId)
    {
        lock (_links) { if (_links.Remove(peerId, out var c)) c.Dispose(); }
        lock (_peerClipboard) _peerClipboard.Remove(peerId);
    }

    /// Called whenever this PC's clipboard changes: sends the text to every connected device that shares its clipboard.
    public void OnLocalClipboardChanged()
    {
        if (!Settings.ClipboardEnabled) return;
        string? text;
        try { text = ClipboardText.Read(); } catch { return; }
        if (string.IsNullOrEmpty(text) || text == _lastClip) return;
        _lastClip = text;
        if (System.Text.Encoding.UTF8.GetByteCount(text) > 1 << 20) return;
        List<(string Id, PeerClient C)> targets;
        lock (_links) targets = _links.Select(kv => (kv.Key, kv.Value)).ToList();
        foreach (var (id, c) in targets)
        {
            bool on;
            lock (_peerClipboard) on = _peerClipboard.GetValueOrDefault(id);
            if (!on) continue;
            _ = Task.Run(async () =>
            {
                try { await c.SetClipboardAsync(text); }
                catch (Exception e) { Log.Write($"Clipboard to {c.Peer.Name}: {e.Message}"); }
            });
        }
    }

    public int ClipboardTargets
    {
        get
        {
            lock (_links) lock (_peerClipboard) return _links.Keys.Count(id => _peerClipboard.GetValueOrDefault(id));
        }
    }

    // ---- folder sync --------------------------------------------------------

    public void AddSyncPair(SyncPair p)
    {
        Settings.SyncPairs.Add(p);
        Settings.Save();
        Raise();
        _ = SyncAllAsync(p.Id);
    }

    public const string SyncFolderName = "LocalFiles Sync";

    /// Right-click › Sync with LocalFiles: creates "LocalFiles Sync\<folder>" on the device and keeps the two in step.
    public async Task<bool> QuickSyncAsync(string localFolder, PeerInfo peer, Window? owner)
    {
        localFolder = Path.TrimEndingDirectorySeparator(Path.GetFullPath(localFolder));
        if (Settings.SyncPairs.Any(p => string.Equals(p.LocalPath, localFolder, StringComparison.OrdinalIgnoreCase)))
        {
            ShowError(owner, "That folder is already being synced. See the Sync page.");
            return false;
        }
        var client = await ConnectAsync(peer, owner ?? Application.Current.MainWindow);
        if (client == null) return false;
        try
        {
            if (!Settings.SavedPeers.ContainsKey(peer.Id))
            {
                ShowError(owner, $"To sync, {peer.Name} has to trust this PC. Try again and tick \"Trust this PC\" when it asks for the PIN.");
                return false;
            }
            var (roots, _) = await client.RootsAsync();
            var root = roots.FirstOrDefault(r => !r.ReadOnly);
            if (root == null)
            {
                ShowError(owner, $"{peer.Name} has no shared folder that accepts changes (they're all read-only).");
                return false;
            }
            var name = Path.GetFileName(localFolder);
            if (string.IsNullOrEmpty(name)) name = "Drive " + localFolder.TrimEnd(':', '\\');
            try { await client.MkdirAsync(root.Id, "", SyncFolderName); } catch (PeerException e) when (e.Status == 409) { }
            string remote;
            try { remote = await client.MkdirAsync(root.Id, SyncFolderName, name); }
            catch (PeerException e) when (e.Status == 409) { remote = $"{SyncFolderName}/{name}"; }
            AddSyncPair(new SyncPair
            {
                LocalPath = localFolder, PeerId = peer.Id, PeerName = peer.Name,
                Root = root.Id, RootName = root.Name, RemotePath = remote.Trim('/'),
            });
            return true;
        }
        catch (Exception e)
        {
            ShowError(owner, $"Couldn't set up sync with {peer.Name}: {e.Message}");
            return false;
        }
        finally { client.Dispose(); }
    }

    public void RemoveSyncPair(string id)
    {
        Settings.SyncPairs.RemoveAll(p => p.Id == id);
        Settings.Save();
        try { File.Delete(Settings.SyncStatePath(id)); } catch { }
        Raise();
    }

    public void SetSyncEnabled(string id, bool on)
    {
        var p = Settings.SyncPairs.FirstOrDefault(x => x.Id == id);
        if (p == null) return;
        p.Enabled = on;
        Settings.Save();
        Raise();
        if (on) _ = SyncAllAsync(id);
    }

    /// Runs every enabled sync pair whose device is on the network (or just one pair).
    public async Task SyncAllAsync(string? onlyId = null)
    {
        if (!await _syncLock.WaitAsync(0)) return;
        Syncing = true;
        Raise();
        try
        {
            foreach (var pair in Settings.SyncPairs.Where(p => p.Enabled && (onlyId == null || p.Id == onlyId)).ToList())
            {
                var peer = Discovery.Peers.FirstOrDefault(p => p.Id == pair.PeerId);
                if (peer == null) { pair.LastResult = $"Waiting for {pair.PeerName} to be on the network"; continue; }
                if (!Settings.SavedPeers.ContainsKey(peer.Id)) { pair.LastResult = $"Open {pair.PeerName} once and tick \"Trust this PC\" so it can sync without the PIN"; continue; }
                try
                {
                    PeerClient? c;
                    lock (_links) _links.TryGetValue(peer.Id, out c);
                    if (c == null || c.Peer.Host != peer.Host || c.Peer.Port != peer.Port)
                    {
                        c?.Dispose();
                        c = await ConnectAsync(peer, null);
                        if (c == null) { pair.LastResult = $"Couldn't sign in to {pair.PeerName}"; continue; }
                        lock (_links) _links[peer.Id] = c;
                    }
                    SyncSummary summary;
                    try { summary = await SyncEngine.RunAsync(pair, c, Settings.SyncStatePath(pair.Id), RecycleBin.Send, m => Log.Write($"sync: {m}")); }
                    catch (PeerException e) when (e.Status == 401)
                    {
                        // Token expired (the other device restarted): sign in again once.
                        c.Dispose();
                        c = await ConnectAsync(peer, null);
                        if (c == null) throw;
                        lock (_links) _links[peer.Id] = c;
                        summary = await SyncEngine.RunAsync(pair, c, Settings.SyncStatePath(pair.Id), RecycleBin.Send, m => Log.Write($"sync: {m}"));
                    }
                    pair.LastSync = DateTime.UtcNow;
                    pair.LastResult = summary.ToString();
                }
                catch (Exception e)
                {
                    pair.LastResult = $"Failed: {e.Message}";
                    Log.Write($"Sync {pair.LocalPath} failed: {e}");
                }
                Raise();
            }
            Settings.Save();
        }
        finally
        {
            Syncing = false;
            _syncLock.Release();
            Raise();
        }
    }

    public void Dispose()
    {
        try { _syncTimer?.Dispose(); } catch { }
        try { _linkTimer?.Dispose(); } catch { }
        try { _server?.Stop(); } catch { }
        try { Discovery.Dispose(); } catch { }
    }

    public static void ShowError(Window? owner, string message) =>
        MessageBox.Show(owner!, message, "LocalFiles", MessageBoxButton.OK, MessageBoxImage.Warning);
}
