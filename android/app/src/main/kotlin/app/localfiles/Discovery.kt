package app.localfiles

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.localfiles.core.PeerClient
import app.localfiles.core.PeerInfo
import app.localfiles.core.Protocol
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.ArrayDeque

/**
 * Finds other LocalFiles devices with Android's NSD (mDNS/DNS-SD) and announces this one while sharing.
 * Fallbacks: devices added by address, and a scan of the local /24 networks.
 */
class Discovery(private val ctx: Context, private val selfId: () -> String, private val scope: CoroutineScope) {
    private val nsd = ctx.getSystemService(NsdManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val wifi = ctx.applicationContext.getSystemService(WifiManager::class.java)
    private var multicastLock: WifiManager.MulticastLock? = null

    /** Peers by device id. */
    val peers = mutableStateMapOf<String, PeerInfo>()
    var scanning by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)

    private val instanceToId = HashMap<String, String>()
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var registration: NsdManager.RegistrationListener? = null

    fun add(p: PeerInfo) {
        if (p.id == selfId() || p.id.isEmpty()) return
        val old = peers[p.id]
        // Keep a manually added address if mDNS later finds the same device.
        if (old != null && old.manual && !p.manual) return
        peers[p.id] = p
    }

    // ---- browsing -------------------------------------------------------------------------------

    fun start() {
        if (discoveryListener != null) return
        multicastLock = wifi?.createMulticastLock("localfiles")?.apply { setReferenceCounted(false); acquire() }
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) { main.post { error = null } }
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                main.post { error = "Automatic discovery isn't available ($errorCode). Use Add by address or Scan network."; discoveryListener = null }
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) { main.post { enqueue(info) } }
            override fun onServiceLost(info: NsdServiceInfo) {
                main.post {
                    val id = instanceToId.remove(info.serviceName) ?: return@post
                    if (peers[id]?.manual == false) peers.remove(id)
                }
            }
        }
        discoveryListener = l
        runCatching { nsd.discoverServices(Protocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l) }
            .onFailure { error = "Automatic discovery isn't available: ${it.message}"; discoveryListener = null }
        loadManual()
    }

    fun stop() {
        discoveryListener?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discoveryListener = null
        multicastLock?.let { runCatching { it.release() } }
        multicastLock = null
    }

    fun refresh() {
        stop()
        peers.entries.removeAll { !it.value.manual }
        instanceToId.clear()
        start()
    }

    private fun enqueue(info: NsdServiceInfo) {
        resolveQueue.add(info)
        pump()
    }

    // NSD resolves one service at a time (before Android 14), so resolve them in turn.
    private fun pump() {
        if (resolving) return
        val next = resolveQueue.poll() ?: return
        resolving = true
        @Suppress("DEPRECATION")
        nsd.resolveService(next, object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                main.post {
                    resolving = false
                    if (errorCode == NsdManager.FAILURE_ALREADY_ACTIVE) main.postDelayed({ enqueue(next) }, 500)
                    pump()
                }
            }
            override fun onServiceResolved(info: NsdServiceInfo) {
                main.post { resolving = false; pump() }
                resolved(info)
            }
        })
    }

    private fun txt(info: NsdServiceInfo, k: String) = info.attributes[k]?.let { String(it, Charsets.UTF_8) }

    @Suppress("DEPRECATION")
    private fun resolved(info: NsdServiceInfo) {
        val id = txt(info, "id") ?: return
        if (id == selfId()) return
        if ((txt(info, "v")?.toIntOrNull() ?: 0) < Protocol.VERSION) return
        val host = info.host ?: return
        val addr = host.hostAddress?.substringBefore('%') ?: return
        val port = info.port
        scope.launch(Dispatchers.IO) {
            val p = PeerClient.probe(addr, port, 3000) ?: return@launch
            withContext(Dispatchers.Main) {
                instanceToId[info.serviceName] = p.id
                add(p)
            }
        }
    }

    // ---- announcing -----------------------------------------------------------------------------

    fun register(name: String, port: Int, id: String, fingerprint: String) {
        unregister()
        val info = NsdServiceInfo().apply {
            serviceName = name
            serviceType = Protocol.SERVICE_TYPE
            setPort(port)
            setAttribute("id", id)
            setAttribute("fp", fingerprint)
            setAttribute("v", Protocol.VERSION.toString())
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {}
            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                main.post { error = "Couldn't announce this phone on the network ($errorCode). Others can still add it by address." }
            }
            override fun onServiceUnregistered(info: NsdServiceInfo) {}
            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {}
        }
        registration = l
        runCatching { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, l) }
    }

    fun unregister() {
        registration?.let { runCatching { nsd.unregisterService(it) } }
        registration = null
    }

    // ---- manual and scan ------------------------------------------------------------------------

    private fun parse(address: String): Pair<String, Int>? {
        val a = address.trim().removePrefix("https://").removePrefix("http://").trimEnd('/')
        if (a.isEmpty()) return null
        if (a.startsWith("[")) {
            val host = a.substringAfter('[').substringBefore(']')
            val port = a.substringAfter("]:", "").toIntOrNull() ?: Protocol.DEFAULT_PORT
            return host to port
        }
        val colon = a.count { it == ':' }
        return if (colon == 1) a.substringBefore(':') to (a.substringAfter(':').toIntOrNull() ?: Protocol.DEFAULT_PORT)
        else a to Protocol.DEFAULT_PORT
    }

    /** Adds a device by "host[:port]". Returns null on success, else an error message. */
    suspend fun addManual(address: String, save: Boolean = true): String? {
        val (host, port) = parse(address) ?: return "Enter an address like 192.168.1.20"
        val p = withContext(Dispatchers.IO) { PeerClient.probe(host, port, 4000, manual = true) }
            ?: return "No LocalFiles device answered at $host:$port. Check that sharing is on there, and that it runs the latest LocalFiles."
        if (p.id == selfId()) return "That's this phone."
        add(p)
        if (save) state?.settings?.let { it.manualPeers = it.manualPeers + "$host:$port" }
        return null
    }

    var state: AppState? = null

    private fun loadManual() {
        val list = state?.settings?.manualPeers ?: return
        for (a in list) scope.launch { addManual(a, save = false) }
    }

    fun forget(p: PeerInfo) {
        peers.remove(p.id)
        state?.settings?.let { s -> s.manualPeers = s.manualPeers.filter { it != "${p.host}:${p.port}" } }
    }

    /** Tries every address on this phone's /24 networks. */
    fun scan() {
        if (scanning) return
        scanning = true
        scope.launch {
            val hosts = withContext(Dispatchers.IO) { subnetHosts() }
            val gate = Semaphore(48)
            withContext(Dispatchers.IO) {
                hosts.map { h ->
                    async { gate.withPermit { PeerClient.probe(h, Protocol.DEFAULT_PORT, 900, manual = false) } }
                }.awaitAll()
            }.filterNotNull().forEach { add(it) }
            scanning = false
        }
    }

    private fun subnetHosts(): List<String> {
        val out = LinkedHashSet<String>()
        for (ni in NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()) {
            if (!ni.isUp || ni.isLoopback) continue
            for (a in ni.interfaceAddresses) {
                val ip = a.address as? Inet4Address ?: continue
                if (!ip.isSiteLocalAddress) continue
                val b = ip.address
                val self = ip.hostAddress
                for (i in 1..254) {
                    val h = "${b[0].toInt() and 255}.${b[1].toInt() and 255}.${b[2].toInt() and 255}.$i"
                    if (h != self) out += h
                }
            }
        }
        return out.toList()
    }

    /** This phone's IPv4 addresses on the local network, for display. */
    fun localAddresses(): List<String> =
        NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
            .filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .filterIsInstance<Inet4Address>()
            .mapNotNull { it.hostAddress }
}
