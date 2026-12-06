using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace LocalFiles.Core;

/// A small, self-contained mDNS / DNS-SD (Bonjour) client and responder for one service type.
/// Every socket and parse operation is guarded: network trouble never throws out of this class,
/// it just means fewer devices are found (the IP and scan fallbacks still work).
public sealed class Mdns : IDisposable
{
    static readonly IPAddress Group = IPAddress.Parse("224.0.0.251");
    const int MdnsPort = 5353;
    const ushort TypeA = 1, TypePtr = 12, TypeTxt = 16, TypeSrv = 33, TypeAny = 255;

    public sealed record Instance(string FullName, string? Target, int Port, Dictionary<string, string> Txt);

    readonly string _serviceType;   // "_localfiles._tcp.local"
    readonly object _lock = new();
    Socket? _socket;
    CancellationTokenSource? _cts;
    readonly Dictionary<string, (string Target, int Port)> _srv = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, Dictionary<string, string>> _txt = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, HashSet<IPAddress>> _addrs = new(StringComparer.OrdinalIgnoreCase);
    readonly HashSet<string> _instances = new(StringComparer.OrdinalIgnoreCase);

    // What we advertise (null when not advertising).
    string? _myInstance;   // "Ahmad PC._localfiles._tcp.local"
    string? _myHost;       // "Ahmad-PC-lf.local"
    int _myPort;
    Dictionary<string, string> _myTxt = [];

    /// Raised (on a background thread) when an instance has a resolved address.
    public event Action<Instance, IPAddress[]>? Resolved;
    /// Raised when an instance says goodbye.
    public event Action<string>? Removed;
    public event Action<string>? Log;

    public Mdns(string serviceType) => _serviceType = serviceType.TrimEnd('.') + ".local";

    public string? LastError { get; private set; }

    public void Start()
    {
        if (_socket != null) return;
        try
        {
            var s = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
            if (OperatingSystem.IsWindows()) s.ExclusiveAddressUse = false;
            s.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            // macOS/Linux also need SO_REUSEPORT to share 5353 with the system's mDNS responder.
            try
            {
                if (OperatingSystem.IsMacOS()) s.SetRawSocketOption(0xffff, 0x0200, BitConverter.GetBytes(1));
                else if (OperatingSystem.IsLinux()) s.SetRawSocketOption(1, 15, BitConverter.GetBytes(1));
            }
            catch (Exception e) { Log?.Invoke($"mDNS: SO_REUSEPORT failed: {e.Message}"); }
            s.Bind(new IPEndPoint(IPAddress.Any, MdnsPort));
            s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 255);
            s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastLoopback, true);
            int joined = 0;
            foreach (var a in LocalIPv4())
            {
                try { s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership, new MulticastOption(Group, a)); joined++; }
                catch (Exception e) { Log?.Invoke($"mDNS: could not join on {a}: {e.Message}"); }
            }
            if (joined == 0)
            {
                try { s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.AddMembership, new MulticastOption(Group)); } catch { }
            }
            _socket = s;
            Log?.Invoke($"mDNS: listening, joined {joined} interface(s): {string.Join(", ", LocalIPv4())}");
            _cts = new CancellationTokenSource();
            _ = Task.Run(() => ReceiveLoop(s, _cts.Token));
        }
        catch (Exception e)
        {
            LastError = e.Message;
            Log?.Invoke($"mDNS unavailable: {e.Message}");
        }
    }

    public void Dispose()
    {
        try { StopAdvertising(); } catch { }
        try { _cts?.Cancel(); } catch { }
        try { _socket?.Close(); } catch { }
        _socket = null;
    }

    // ---- client -------------------------------------------------------------

    /// Asks the network who offers the service.
    public void Query()
    {
        var m = new DnsWriter();
        m.Header(id: 0, flags: 0, qd: 1, an: 0, ns: 0, ar: 0);
        m.Question(_serviceType, TypePtr);
        Send(m.ToArray());
    }

    void QueryInstance(string instance, string? target)
    {
        var m = new DnsWriter();
        m.Header(0, 0, (ushort)(target == null ? 2 : 3), 0, 0, 0);
        m.Question(instance, TypeSrv);
        m.Question(instance, TypeTxt);
        if (target != null) m.Question(target, TypeA);
        Send(m.ToArray());
    }

    // ---- responder ----------------------------------------------------------

    public void Advertise(string instanceLabel, int port, Dictionary<string, string> txt)
    {
        var label = Sanitize(instanceLabel, allowSpaces: true);
        var host = Sanitize(Environment.MachineName, allowSpaces: false) + "-lf";
        lock (_lock)
        {
            _myInstance = $"{label}.{_serviceType}";
            _myHost = $"{host}.local";
            _myPort = port;
            _myTxt = txt;
        }
        // Announce twice, a second apart (RFC 6762 §8.3).
        SendAnnouncement(ttl: 4500);
        _ = Task.Delay(1000).ContinueWith(_ => SendAnnouncement(4500));
    }

    public void StopAdvertising()
    {
        bool had;
        lock (_lock) had = _myInstance != null;
        if (had) SendAnnouncement(ttl: 0); // goodbye
        lock (_lock) { _myInstance = null; _myHost = null; }
    }

    // Each interface gets an announcement carrying only its own address (RFC 6762 §6.2), so a
    // device on the Wi-Fi never learns a VirtualBox/Hyper-V/WSL address it can't reach.
    void SendAnnouncement(uint ttl)
    {
        var ifaces = LocalIPv4();
        if (ifaces.Count == 0)
        {
            var msg = BuildResponse(ttl, []);
            if (msg != null) SendOn(msg, IPAddress.Any);
            return;
        }
        foreach (var a in ifaces)
        {
            var msg = BuildResponse(ttl, [a]);
            if (msg != null) SendOn(msg, a);
        }
    }

    /// The local addresses on the same subnet as `remote`, or all of them if none match.
    public static List<IPAddress> AddressesFor(IPAddress remote)
    {
        var all = LocalIPv4WithMask();
        var rb = remote.GetAddressBytes();
        var same = all.Where(x =>
        {
            var ab = x.Ip.GetAddressBytes(); var mb = x.Mask.GetAddressBytes();
            for (int i = 0; i < 4; i++) if ((ab[i] & mb[i]) != (rb[i] & mb[i])) return false;
            return true;
        }).Select(x => x.Ip).ToList();
        return same.Count > 0 ? same : all.Select(x => x.Ip).ToList();
    }

    byte[]? BuildResponse(uint ttl, List<IPAddress> ips)
    {
        string? inst, host; int port; Dictionary<string, string> txt;
        lock (_lock) { inst = _myInstance; host = _myHost; port = _myPort; txt = _myTxt; }
        if (inst == null || host == null) return null;
        var m = new DnsWriter();
        m.Header(0, 0x8400, 0, (ushort)(3 + ips.Count), 0, 0);
        m.Ptr(_serviceType, inst, ttl);
        m.Srv(inst, host, (ushort)port, ttl);
        m.Txt(inst, txt, ttl);
        foreach (var ip in ips) m.A(host, ip, ttl);
        return m.ToArray();
    }

    // ---- networking ---------------------------------------------------------

    void Send(byte[] data)
    {
        var ifaces = LocalIPv4();
        if (ifaces.Count == 0) ifaces = [IPAddress.Any];
        foreach (var a in ifaces) SendOn(data, a);
    }

    void SendOn(byte[] data, IPAddress iface)
    {
        var s = _socket;
        if (s == null) return;
        try
        {
            if (!iface.Equals(IPAddress.Any))
                s.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, iface.GetAddressBytes());
            s.SendTo(data, new IPEndPoint(Group, MdnsPort));
        }
        catch { /* interface went away, or no route: ignore */ }
    }

    async Task ReceiveLoop(Socket s, CancellationToken ct)
    {
        var buf = new byte[9000];
        while (!ct.IsCancellationRequested)
        {
            try
            {
                EndPoint from = new IPEndPoint(IPAddress.Any, 0);
                var r = await s.ReceiveFromAsync(buf, SocketFlags.None, from, ct);
                Handle(buf.AsSpan(0, r.ReceivedBytes).ToArray(), (IPEndPoint)r.RemoteEndPoint);
            }
            catch (OperationCanceledException) { return; }
            catch (ObjectDisposedException) { return; }
            catch (Exception)
            {
                // e.g. ICMP "connection reset" on Windows; keep listening.
                try { await Task.Delay(200, ct); } catch { return; }
            }
        }
    }

    void Handle(byte[] data, IPEndPoint from)
    {
        DnsMessage msg;
        try { msg = DnsMessage.Parse(data); } catch { return; }
        try
        {
            if (!msg.IsResponse) { AnswerQuery(msg, from); return; }
            Ingest(msg);
        }
        catch { /* never let a bad packet take us down */ }
    }

    void AnswerQuery(DnsMessage q, IPEndPoint from)
    {
        string? inst, host;
        lock (_lock) { inst = _myInstance; host = _myHost; }
        if (inst == null) return;
        bool relevant = q.Questions.Any(x =>
            Eq(x.Name, _serviceType) || Eq(x.Name, inst) || Eq(x.Name, host!) || Eq(x.Name, "_services._dns-sd._udp.local"));
        if (!relevant) return;
        if (from.Port != MdnsPort)
        {
            // Legacy unicast query: reply directly, with the addresses on the asker's subnet.
            var resp = BuildResponse(4500, AddressesFor(from.Address));
            if (resp == null) return;
            try { _socket?.SendTo(resp, from); } catch { }
        }
        else
        {
            SendAnnouncement(4500);
        }
    }

    void Ingest(DnsMessage m)
    {
        var touched = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var goodbyes = new List<string>();
        lock (_lock)
        {
            foreach (var r in m.Records)
            {
                switch (r.Type)
                {
                    case TypePtr when Eq(r.Name, _serviceType) && r.Target != null:
                        if (r.Ttl == 0) { _instances.Remove(r.Target); goodbyes.Add(r.Target); }
                        else { _instances.Add(r.Target); touched.Add(r.Target); }
                        break;
                    case TypeSrv when r.Target != null:
                        _srv[r.Name] = (r.Target, r.Port);
                        touched.Add(r.Name);
                        break;
                    case TypeTxt when r.Txt != null:
                        _txt[r.Name] = r.Txt;
                        break;
                    case TypeA when r.Address != null:
                        if (!_addrs.TryGetValue(r.Name, out var set)) _addrs[r.Name] = set = [];
                        set.Add(r.Address);
                        foreach (var kv in _srv.Where(kv => Eq(kv.Value.Target, r.Name))) touched.Add(kv.Key);
                        break;
                }
            }
        }
        foreach (var g in goodbyes) Removed?.Invoke(g);
        foreach (var inst in touched)
        {
            if (!inst.EndsWith(_serviceType, StringComparison.OrdinalIgnoreCase)) continue;
            (string Target, int Port) srv;
            IPAddress[]? ips = null;
            Dictionary<string, string> txt;
            lock (_lock)
            {
                if (!_srv.TryGetValue(inst, out srv)) srv = (null!, 0);
                if (srv.Target != null && _addrs.TryGetValue(srv.Target, out var set)) ips = set.ToArray();
                txt = _txt.TryGetValue(inst, out var t) ? t : [];
            }
            if (srv.Target == null || ips == null || ips.Length == 0)
            {
                QueryInstance(inst, srv.Target);
                continue;
            }
            Resolved?.Invoke(new Instance(inst, srv.Target, srv.Port, txt), ips);
        }
    }

    // ---- helpers ------------------------------------------------------------

    static bool Eq(string a, string b) => string.Equals(a.TrimEnd('.'), b.TrimEnd('.'), StringComparison.OrdinalIgnoreCase);

    static string Sanitize(string s, bool allowSpaces)
    {
        var sb = new StringBuilder();
        foreach (var c in s)
        {
            if (c == '.') continue;
            if (char.IsLetterOrDigit(c) || c == '-' || c == '_' || (allowSpaces && (c == ' ' || c == '\'' || c == '(' || c == ')'))) sb.Append(c);
            else if (!allowSpaces) sb.Append('-');
        }
        var r = sb.ToString().Trim();
        if (r.Length == 0) r = "LocalFiles";
        while (Encoding.UTF8.GetByteCount(r) > 63) r = r[..^1];
        return r;
    }

    public static List<IPAddress> LocalIPv4() => LocalIPv4WithMask().Select(x => x.Ip).ToList();

    public static List<(IPAddress Ip, IPAddress Mask)> LocalIPv4WithMask()
    {
        var list = new List<(IPAddress Ip, IPAddress Mask)>();
        try
        {
            foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
            {
                try
                {
                    if (ni.OperationalStatus != OperationalStatus.Up) continue;
                    if (ni.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) continue;
                    if (!ni.SupportsMulticast) continue;
                    foreach (var ua in ni.GetIPProperties().UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        var b = ua.Address.GetAddressBytes();
                        if (b[0] == 169 && b[1] == 254) continue;
                        list.Add((ua.Address, ua.IPv4Mask ?? IPAddress.Parse("255.255.255.0")));
                    }
                }
                catch { }
            }
        }
        catch { }
        return list.DistinctBy(x => x.Ip).ToList();
    }
}

// ---- DNS wire format ---------------------------------------------------------

sealed class DnsRecord
{
    public string Name = "";
    public ushort Type;
    public uint Ttl;
    public string? Target;       // PTR target / SRV target
    public int Port;             // SRV
    public IPAddress? Address;   // A
    public Dictionary<string, string>? Txt;
}

sealed class DnsQuestion { public string Name = ""; public ushort Type; }

sealed class DnsMessage
{
    public bool IsResponse;
    public List<DnsQuestion> Questions = [];
    public List<DnsRecord> Records = [];

    public static DnsMessage Parse(byte[] b)
    {
        if (b.Length < 12) throw new FormatException();
        var m = new DnsMessage { IsResponse = (b[2] & 0x80) != 0 };
        int qd = U16(b, 4), an = U16(b, 6), ns = U16(b, 8), ar = U16(b, 10);
        int pos = 12;
        for (int i = 0; i < qd; i++)
        {
            var name = ReadName(b, ref pos);
            var type = (ushort)U16(b, pos); pos += 4;
            m.Questions.Add(new DnsQuestion { Name = name, Type = type });
        }
        for (int i = 0; i < an + ns + ar; i++)
        {
            var r = new DnsRecord { Name = ReadName(b, ref pos) };
            r.Type = (ushort)U16(b, pos);
            r.Ttl = (uint)(U16(b, pos + 4) << 16 | U16(b, pos + 6));
            int len = U16(b, pos + 8);
            pos += 10;
            int end = pos + len;
            if (end > b.Length) throw new FormatException();
            switch (r.Type)
            {
                case 12: { int p = pos; r.Target = ReadName(b, ref p); break; }
                case 33: { r.Port = U16(b, pos + 4); int p = pos + 6; r.Target = ReadName(b, ref p); break; }
                case 1 when len == 4: r.Address = new IPAddress(b.AsSpan(pos, 4)); break;
                case 16:
                    r.Txt = [];
                    for (int p = pos; p < end;)
                    {
                        int l = b[p++];
                        if (p + l > end) break;
                        var s = Encoding.UTF8.GetString(b, p, l);
                        p += l;
                        int eq = s.IndexOf('=');
                        if (eq > 0) r.Txt[s[..eq]] = s[(eq + 1)..]; else if (s.Length > 0) r.Txt[s] = "";
                    }
                    break;
            }
            pos = end;
            m.Records.Add(r);
        }
        return m;
    }

    static int U16(byte[] b, int p) => p + 1 < b.Length ? (b[p] << 8) | b[p + 1] : throw new FormatException();

    static string ReadName(byte[] b, ref int pos)
    {
        var labels = new List<string>();
        int p = pos, jumps = 0;
        bool jumped = false;
        while (true)
        {
            if (p >= b.Length) throw new FormatException();
            int len = b[p];
            if (len == 0) { p++; break; }
            if ((len & 0xC0) == 0xC0)
            {
                if (++jumps > 20) throw new FormatException();
                int ptr = ((len & 0x3F) << 8) | b[p + 1];
                if (!jumped) pos = p + 2;
                jumped = true;
                p = ptr;
                continue;
            }
            p++;
            if (p + len > b.Length) throw new FormatException();
            labels.Add(Encoding.UTF8.GetString(b, p, len));
            p += len;
        }
        if (!jumped) pos = p;
        return string.Join('.', labels);
    }
}

sealed class DnsWriter
{
    readonly List<byte> _b = [];
    public byte[] ToArray() => [.. _b];

    void U16(int v) { _b.Add((byte)(v >> 8)); _b.Add((byte)v); }
    void U32(uint v) { U16((int)(v >> 16)); U16((int)(v & 0xFFFF)); }

    public void Header(ushort id, ushort flags, ushort qd, ushort an, ushort ns, ushort ar)
    {
        U16(id); U16(flags); U16(qd); U16(an); U16(ns); U16(ar);
    }

    void Name(string name)
    {
        // The first label (an instance name) may contain dots-free free text; split on dots otherwise.
        foreach (var label in SplitName(name))
        {
            var bytes = Encoding.UTF8.GetBytes(label);
            _b.Add((byte)Math.Min(bytes.Length, 63));
            _b.AddRange(bytes.Take(63));
        }
        _b.Add(0);
    }

    static IEnumerable<string> SplitName(string name) => name.TrimEnd('.').Split('.', StringSplitOptions.RemoveEmptyEntries);

    public void Question(string name, ushort type) { Name(name); U16(type); U16(1); }

    void RecordHead(string name, ushort type, uint ttl, bool flush)
    {
        Name(name); U16(type); U16(flush ? 0x8001 : 1); U32(ttl);
    }

    void WithLength(Action body)
    {
        int at = _b.Count;
        U16(0);
        int start = _b.Count;
        body();
        int len = _b.Count - start;
        _b[at] = (byte)(len >> 8); _b[at + 1] = (byte)len;
    }

    public void Ptr(string name, string target, uint ttl) { RecordHead(name, 12, ttl, false); WithLength(() => Name(target)); }
    public void Srv(string name, string target, ushort port, uint ttl)
    {
        RecordHead(name, 33, ttl, true);
        WithLength(() => { U16(0); U16(0); U16(port); Name(target); });
    }
    public void Txt(string name, Dictionary<string, string> kv, uint ttl)
    {
        RecordHead(name, 16, ttl, true);
        WithLength(() =>
        {
            if (kv.Count == 0) { _b.Add(0); return; }
            foreach (var (k, v) in kv)
            {
                var bytes = Encoding.UTF8.GetBytes($"{k}={v}");
                _b.Add((byte)Math.Min(bytes.Length, 255));
                _b.AddRange(bytes.Take(255));
            }
        });
    }
    public void A(string name, IPAddress ip, uint ttl) { RecordHead(name, 1, ttl, true); WithLength(() => _b.AddRange(ip.GetAddressBytes())); }
}
