using System.Collections.Concurrent;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace LocalFiles.Core;

/// Announces this device and finds others: Bonjour/mDNS first, with manual
/// addresses and a subnet scan as fallbacks.
public sealed class Discovery : IDisposable
{
    readonly string _selfId;
    readonly ConcurrentDictionary<string, PeerInfo> _peers = new();
    readonly ConcurrentDictionary<string, string> _instanceToId = new(StringComparer.OrdinalIgnoreCase);
    readonly ConcurrentDictionary<string, byte> _probing = new();
    Mdns? _mdns;
    Timer? _requery;
    (string Name, int Port, string Fp)? _advert;

    public event Action? Changed;
    public string? LastError { get; private set; }
    public bool Scanning { get; private set; }
    public event Action<string>? Log;

    public Discovery(string selfId) => _selfId = selfId;

    public IReadOnlyList<PeerInfo> Peers => _peers.Values.OrderBy(p => p.Name, StringComparer.OrdinalIgnoreCase).ToList();

    void Raise() { try { Changed?.Invoke(); } catch { } }

    public void Add(PeerInfo p)
    {
        if (p.Id == _selfId) return;
        // Keep a manually added address if mDNS later finds the same device.
        _peers.AddOrUpdate(p.Id, p, (_, old) => old.Manual && !p.Manual ? old : p);
        Raise();
    }

    public void Remove(string id)
    {
        if (_peers.TryRemove(id, out _)) Raise();
    }

    public void Start()
    {
        if (_mdns != null) return;
        try
        {
            var m = new Mdns(Protocol.ServiceType);
            m.Log += msg => Log?.Invoke(msg);
            m.Resolved += OnResolved;
            m.Removed += instance =>
            {
                if (_instanceToId.TryRemove(instance, out var id) && _peers.TryGetValue(id, out var p) && !p.Manual) Remove(id);
            };
            m.Start();
            _mdns = m;
            if (m.LastError != null) { LastError = $"Automatic discovery unavailable ({m.LastError}). Use Add by IP or Scan network."; Raise(); }
            if (_advert is { } a) m.Advertise(a.Name, a.Port, Txt(a.Fp));
            // Ask a few times early, then now and then, so devices that missed a query still show up.
            int tick = 0;
            _requery = new Timer(_ =>
            {
                try { if (tick < 3 || tick % 15 == 0) m.Query(); tick++; } catch { }
            }, null, TimeSpan.Zero, TimeSpan.FromSeconds(2));
        }
        catch (Exception ex)
        {
            LastError = $"Automatic discovery unavailable: {ex.Message}";
            Raise();
        }
    }

    public void Query()
    {
        try { _mdns?.Query(); } catch { }
    }

    void OnResolved(Mdns.Instance inst, System.Net.IPAddress[] addrs)
    {
        if (inst.Txt.TryGetValue("id", out var id) && id == _selfId) return;
        if (!inst.Txt.TryGetValue("v", out var v) || !int.TryParse(v, out var ver) || ver < 2) return;
        if (_instanceToId.ContainsKey(inst.FullName) || !_probing.TryAdd(inst.FullName, 0)) return;
        _ = Task.Run(async () =>
        {
            try
            {
                foreach (var a in addrs)
                {
                    var info = await PeerClient.ProbeAsync(a.ToString(), inst.Port);
                    if (info == null) continue;
                    _instanceToId[inst.FullName] = info.Id;
                    Add(info);
                    return;
                }
            }
            catch { }
            finally { _probing.TryRemove(inst.FullName, out _); }
        });
    }

    /// Starts (or updates) announcing this device.
    public void Announce(string name, int port, string fingerprint)
    {
        _advert = (name, port, fingerprint);
        try { _mdns?.Advertise(name, port, Txt(fingerprint)); } catch { }
    }

    Dictionary<string, string> Txt(string fp) => new() { ["id"] = _selfId, ["fp"] = fp, ["v"] = Protocol.Version.ToString() };

    public void StopAnnouncing()
    {
        _advert = null;
        try { _mdns?.StopAdvertising(); } catch { }
    }

    public void Refresh()
    {
        foreach (var p in _peers.Values.Where(p => !p.Manual)) _peers.TryRemove(p.Id, out _);
        _instanceToId.Clear();
        Raise();
        Query();
    }

    /// Adds a device by "host" or "host:port".
    public async Task<PeerInfo?> AddManualAsync(string address)
    {
        var host = address.Trim();
        int port = Protocol.DefaultPort;
        int colon = host.LastIndexOf(':');
        if (colon > 0 && host.Count(c => c == ':') == 1 && int.TryParse(host[(colon + 1)..], out var p))
        {
            port = p;
            host = host[..colon];
        }
        var info = await PeerClient.ProbeAsync(host, port, manual: true);
        if (info != null) Add(info);
        return info;
    }

    /// Fallback when mDNS is blocked: tries every address in the local /24 networks.
    public async Task<int> ScanSubnetAsync()
    {
        if (Scanning) return 0;
        Scanning = true;
        Raise();
        int found = 0;
        try
        {
            var hosts = new List<string>();
            foreach (var a in LocalAddresses())
            {
                var b = IPAddress.Parse(a).GetAddressBytes();
                for (int i = 1; i < 255; i++)
                    if (i != b[3]) hosts.Add($"{b[0]}.{b[1]}.{b[2]}.{i}");
            }
            foreach (var chunk in hosts.Chunk(64))
            {
                var results = await Task.WhenAll(chunk.Select(h => PeerClient.ProbeAsync(h, Protocol.DefaultPort, TimeSpan.FromMilliseconds(800))));
                foreach (var r in results)
                    if (r != null && r.Id != _selfId) { Add(r); found++; }
            }
        }
        finally
        {
            Scanning = false;
            Raise();
        }
        return found;
    }

    /// This device's LAN IPv4 addresses.
    public static List<string> LocalAddresses()
    {
        var list = new List<string>();
        try
        {
            foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (ni.OperationalStatus != OperationalStatus.Up || ni.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                foreach (var ua in ni.GetIPProperties().UnicastAddresses)
                {
                    var a = ua.Address;
                    if (a.AddressFamily != AddressFamily.InterNetwork) continue;
                    var b = a.GetAddressBytes();
                    if (b[0] == 169 && b[1] == 254) continue; // link-local
                    list.Add(a.ToString());
                }
            }
        }
        catch { }
        return list.Distinct().ToList();
    }

    public void Dispose()
    {
        try { _requery?.Dispose(); } catch { }
        try { _mdns?.Dispose(); } catch { }
        _mdns = null;
    }
}
