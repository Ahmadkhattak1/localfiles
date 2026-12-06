using System.Collections.Concurrent;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using Makaretu.Dns;

namespace LocalFiles.Core;

/// Announces this device and finds others: Bonjour/mDNS first, with manual
/// addresses and a subnet scan as fallbacks.
public sealed class Discovery : IDisposable
{
    readonly string _selfId;
    readonly ConcurrentDictionary<string, PeerInfo> _peers = new();
    readonly ConcurrentDictionary<string, (string Target, int Port)> _srv = new(StringComparer.OrdinalIgnoreCase);
    readonly ConcurrentDictionary<string, List<IPAddress>> _hosts = new(StringComparer.OrdinalIgnoreCase);
    readonly ConcurrentDictionary<string, string> _instanceToId = new(StringComparer.OrdinalIgnoreCase);
    readonly ConcurrentDictionary<string, byte> _probing = new();
    MulticastService? _mdns;
    ServiceDiscovery? _sd;
    ServiceProfile? _profile;
    Timer? _requery;

    public event Action? Changed;
    public string? LastError { get; private set; }
    public bool Scanning { get; private set; }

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
            _mdns = new MulticastService { UseIpv6 = false };
            _sd = new ServiceDiscovery(_mdns);
            _mdns.AnswerReceived += (_, e) => Ingest(e.Message);
            _sd.ServiceInstanceDiscovered += (_, e) =>
            {
                Ingest(e.Message);
                var name = e.ServiceInstanceName.ToString();
                if (!_srv.ContainsKey(name)) _mdns.SendQuery(e.ServiceInstanceName, type: DnsType.SRV);
                TryResolve(name);
            };
            _sd.ServiceInstanceShutdown += (_, e) =>
            {
                if (_instanceToId.TryRemove(e.ServiceInstanceName.ToString(), out var id) && _peers.TryGetValue(id, out var p) && !p.Manual)
                    Remove(id);
            };
            _mdns.Start();
            if (_profile != null) { _sd.Advertise(_profile); _sd.Announce(_profile); }
            Query();
            // Keep asking now and then so devices that missed our first query still show up.
            _requery = new Timer(_ => Query(), null, TimeSpan.FromSeconds(5), TimeSpan.FromSeconds(30));
        }
        catch (Exception ex)
        {
            LastError = $"Automatic discovery unavailable: {ex.Message}";
            Raise();
        }
    }

    public void Query()
    {
        try { _sd?.QueryServiceInstances(Protocol.ServiceType); } catch { }
    }

    void Ingest(Message m)
    {
        foreach (var r in m.Answers.Concat(m.AdditionalRecords))
        {
            switch (r)
            {
                case SRVRecord srv:
                    _srv[srv.Name.ToString()] = (srv.Target.ToString(), srv.Port);
                    if (!_hosts.ContainsKey(srv.Target.ToString())) _mdns?.SendQuery(srv.Target, type: DnsType.A);
                    break;
                case ARecord a:
                    _hosts.AddOrUpdate(a.Name.ToString(), [a.Address], (_, l) => l.Contains(a.Address) ? l : [.. l, a.Address]);
                    break;
            }
        }
        foreach (var name in _srv.Keys.Where(k => k.Contains(Protocol.ServiceType, StringComparison.OrdinalIgnoreCase)))
            TryResolve(name);
    }

    void TryResolve(string instance)
    {
        if (!_srv.TryGetValue(instance, out var srv) || !_hosts.TryGetValue(srv.Target, out var addrs)) return;
        if (_instanceToId.ContainsKey(instance) || !_probing.TryAdd(instance, 0)) return;
        _ = Task.Run(async () =>
        {
            try
            {
                foreach (var a in addrs.ToList())
                {
                    var info = await PeerClient.ProbeAsync(a.ToString(), srv.Port);
                    if (info == null) continue;
                    _instanceToId[instance] = info.Id;
                    Add(info);
                    return;
                }
            }
            finally { _probing.TryRemove(instance, out _); }
        });
    }

    /// Starts (or updates) announcing this device.
    public void Announce(string name, int port)
    {
        StopAnnouncing();
        try
        {
            var safe = new string(name.Where(ch => ch != '.').ToArray()).Trim();
            if (safe.Length == 0) safe = "LocalFiles";
            _profile = new ServiceProfile(safe, Protocol.ServiceType, (ushort)port);
            _profile.AddProperty("id", _selfId);
            if (_sd != null) { _sd.Advertise(_profile); _sd.Announce(_profile); }
        }
        catch (Exception ex)
        {
            LastError = $"Could not announce this device: {ex.Message}";
            Raise();
        }
    }

    public void StopAnnouncing()
    {
        try { if (_profile != null) _sd?.Unadvertise(_profile); } catch { }
        _profile = null;
    }

    public void Refresh()
    {
        foreach (var p in _peers.Values.Where(p => !p.Manual)) _peers.TryRemove(p.Id, out _);
        _instanceToId.Clear();
        _srv.Clear();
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
        _requery?.Dispose();
        StopAnnouncing();
        try { _sd?.Dispose(); } catch { }
        try { _mdns?.Stop(); } catch { }
        _mdns = null;
        _sd = null;
    }
}
