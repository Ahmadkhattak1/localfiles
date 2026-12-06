import Foundation
import Network

/// Finds other LocalFiles devices: Bonjour browsing, plus manual addresses and a subnet scan.
/// (Announcing this device is done by the FileServer's listener.)
@MainActor
final class Discovery: ObservableObject {
    @Published private(set) var peers: [PeerInfo] = []
    @Published private(set) var scanning = false
    @Published var lastError: String?

    private let selfId: String
    private var browser: NWBrowser?
    private var byId: [String: PeerInfo] = [:]
    private var serviceToId: [String: String] = [:]
    private var resolving: Set<String> = []

    init(selfId: String) { self.selfId = selfId }

    private func publish() {
        peers = byId.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func add(_ p: PeerInfo) {
        guard p.id != selfId else { return }
        if let old = byId[p.id], old.manual, !p.manual { return } // keep the manual address
        byId[p.id] = p
        publish()
    }

    func remove(id: String) {
        byId[id] = nil
        publish()
    }

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: LFProtocol.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] _, changes in
            Task { @MainActor in self?.handle(changes) }
        }
        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case let .failed(err):
                    self?.lastError = "Automatic discovery stopped: \(err.localizedDescription)"
                    self?.browser = nil
                case let .waiting(err):
                    self?.lastError = "Waiting for local network access: \(err.localizedDescription). " +
                        "Allow LocalFiles under Settings › Privacy › Local Network."
                case .ready:
                    self?.lastError = nil
                default: break
                }
            }
        }
        browser = b
        b.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    func refresh() {
        stop()
        byId = byId.filter { $0.value.manual }
        serviceToId.removeAll()
        publish()
        start()
    }

    private func key(_ e: NWEndpoint) -> String { "\(e)" }

    private func handle(_ changes: Set<NWBrowser.Result.Change>) {
        for change in changes {
            switch change {
            case let .added(r):
                resolve(r)
            case let .changed(_, new, _):
                resolve(new)
            case let .removed(r):
                if let id = serviceToId.removeValue(forKey: key(r.endpoint)), byId[id]?.manual == false {
                    remove(id: id)
                }
            default: break
            }
        }
    }

    /// Connects to the Bonjour service just long enough to learn its address, then asks it who it is.
    private func resolve(_ r: NWBrowser.Result) {
        if case let .bonjour(txt) = r.metadata {
            if txt["id"] == selfId { return }
            if (txt["v"].flatMap { Int($0) } ?? 0) < 2 { return } // an older, incompatible version
        }
        let k = key(r.endpoint)
        guard !resolving.contains(k), serviceToId[k] == nil else { return }
        resolving.insert(k)
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4 // IPv4 is what every platform here can reach
        }
        let conn = NWConnection(to: r.endpoint, using: params)
        var finished = false
        let finish: @MainActor (String?, Int?) -> Void = { [weak self] host, port in
            guard !finished else { return }
            finished = true
            conn.cancel()
            guard let self else { return }
            guard let host, let port else { self.resolving.remove(k); return }
            Task {
                let info = await PeerClient.probe(host: host, port: port)
                self.resolving.remove(k)
                if let info {
                    self.serviceToId[k] = info.id
                    self.add(info)
                }
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                var host: String?
                var port: Int?
                if case let .hostPort(h, p)? = conn.currentPath?.remoteEndpoint {
                    switch h {
                    case let .ipv4(a): host = "\(a)"
                    case let .ipv6(a): host = "\(a)".components(separatedBy: "%").first
                    case let .name(n, _): host = n
                    @unknown default: break
                    }
                    port = Int(p.rawValue)
                }
                Task { @MainActor in finish(host, port) }
            case .failed, .cancelled:
                Task { @MainActor in finish(nil, nil) }
            default: break
            }
        }
        conn.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { Task { @MainActor in finish(nil, nil) } }
    }

    /// Adds a device by "host" or "host:port".
    func addManual(_ address: String) async -> PeerInfo? {
        var host = address.trimmingCharacters(in: .whitespaces)
        var port = Int(LFProtocol.defaultPort)
        if host.filter({ $0 == ":" }).count == 1, let i = host.lastIndex(of: ":"), let p = Int(host[host.index(after: i)...]) {
            port = p
            host = String(host[..<i])
        }
        let info = await PeerClient.probe(host: host, port: port, manual: true)
        if let info { add(info) }
        return info
    }

    /// Fallback when Bonjour is blocked: tries every address in the local /24 networks.
    func scanSubnet() async -> Int {
        guard !scanning else { return 0 }
        scanning = true
        defer { scanning = false }
        var hosts: [String] = []
        for a in Self.localAddresses() {
            let parts = a.split(separator: ".")
            guard parts.count == 4 else { continue }
            let prefix = parts.prefix(3).joined(separator: ".")
            for i in 1..<255 where "\(prefix).\(i)" != a { hosts.append("\(prefix).\(i)") }
        }
        var found = 0
        let port = Int(LFProtocol.defaultPort)
        for chunkStart in stride(from: 0, to: hosts.count, by: 64) {
            let chunk = hosts[chunkStart..<min(chunkStart + 64, hosts.count)]
            let results = await withTaskGroup(of: PeerInfo?.self) { group -> [PeerInfo] in
                for h in chunk { group.addTask { await PeerClient.probe(host: h, port: port, timeout: 0.8) } }
                var out: [PeerInfo] = []
                for await r in group { if let r { out.append(r) } }
                return out
            }
            for r in results where r.id != selfId {
                add(r)
                found += 1
            }
        }
        return found
    }

    /// This device's LAN IPv4 addresses.
    nonisolated static func localAddresses() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(cString: host)
                if !s.hasPrefix("169.254.") { out.append(s) }
            }
        }
        return Array(Set(out)).sorted()
    }
}
