package app.localfiles

import android.app.Activity
import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.localfiles.core.FileServer
import app.localfiles.core.Identity
import app.localfiles.core.PeerClient
import app.localfiles.core.PeerException
import app.localfiles.core.PeerInfo
import app.localfiles.core.SharedRoot
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class LocalFilesApp : Application() {
    lateinit var state: AppState
        private set

    override fun onCreate() {
        super.onCreate()
        instance = this
        state = AppState(this)
    }

    companion object {
        lateinit var instance: LocalFilesApp
            private set
        val state: AppState get() = instance.state
    }
}

/** App-wide state: settings, the server, discovery, signed-in devices, transfers and sync. */
class AppState(val app: Application) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    val settings = Settings(app)
    val identity: Identity = Identity.loadOrCreate(File(app.filesDir, "identity.json"))
    val deviceId: String get() = identity.deviceId
    val discovery = Discovery(app, { deviceId }, scope).also { it.state = this }
    val transfers = Transfers(this)
    val sync = SyncManager(this)
    val relay by lazy { LoopbackRelay() }

    var server by mutableStateOf<FileServer?>(null)
        private set
    var serverError by mutableStateOf<String?>(null)
    val activityLog = mutableStateListOf<String>()
    var trustedVersion by mutableIntStateOf(0)
    var connectedVersion by mutableIntStateOf(0)

    /** Files handed to us with "Share › LocalFiles", waiting for a destination. */
    var pendingShare by mutableStateOf<List<Uri>>(emptyList())

    @Volatile var inForeground = false
        private set
    private var started = 0

    init {
        app.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
            override fun onActivityResumed(a: Activity) { inForeground = true }
            override fun onActivityPaused(a: Activity) { inForeground = false }
            override fun onActivityStarted(a: Activity) { started++ }
            override fun onActivityStopped(a: Activity) { started-- }
            override fun onActivityCreated(a: Activity, b: Bundle?) {}
            override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
            override fun onActivityDestroyed(a: Activity) {}
        })
        // After Application.onCreate returns, so everything is initialised.
        scope.launch {
            if (settings.sharing) startSharing()
            sync.start()
            stayConnected()
        }
        app.getSystemService(android.content.ClipboardManager::class.java)
            .addPrimaryClipChangedListener { onLocalClipboardChanged() }
    }

    companion object { const val SHARED_ID = "shared" }

    fun log(m: String) {
        val t = java.text.SimpleDateFormat("HH:mm", java.util.Locale.getDefault()).format(java.util.Date())
        activityLog.add(0, "$t  $m")
        while (activityLog.size > 50) activityLog.removeAt(activityLog.lastIndex)
        connectedVersion++
    }

    // ---- sharing --------------------------------------------------------------------------------

    fun sharedRoots(): List<SharedRoot> {
        val chosen = settings.roots ?: Storage.volumes(app).take(1)
        return listOf(SharedRoot(SHARED_ID, "Shared files", sharedDir)) +
            chosen.map { SharedRoot(it.id, it.name, File(it.path), it.readOnly) }
    }

    // ---- "Shared files": photos and files added to share, kept in the app's own folder --------

    /** Always shared, needs no storage permission. Files other devices send here land in it too. */
    val sharedDir: File get() = File(app.getExternalFilesDir(null) ?: app.filesDir, "Shared").apply { mkdirs() }
    /** Bumped when files are added to or removed from [sharedDir]. */
    var sharedVersion by mutableIntStateOf(0)
    /** (done, total) while picked items are being copied in. */
    var importProgress by mutableStateOf<Pair<Int, Int>?>(null)
    val recentlyAdded = mutableStateListOf<String>()

    /** Copies picked photos and files into Shared files; each one is on the network as soon as it's copied. */
    fun addToShared(uris: List<Uri>) {
        if (uris.isEmpty()) return
        scope.launch {
            val dir = sharedDir
            importProgress = 0 to uris.size
            for ((i, u) in uris.withIndex()) {
                val f = withContext(Dispatchers.IO) {
                    runCatching {
                        val target = Storage.free(dir, Storage.info(app, u).name)
                        val temp = File(dir, ".${target.name}.adding")
                        app.contentResolver.openInputStream(u)!!.use { inp -> temp.outputStream().use { inp.copyTo(it, 256 * 1024) } }
                        if (!temp.renameTo(target)) { temp.delete(); null } else target
                    }.getOrNull()
                }
                if (f != null) { recentlyAdded += f.path; sharedVersion++ }
                importProgress = (i + 1) to uris.size
            }
            importProgress = null
            updateService()
        }
    }

    /** Copies photos and videos into the Gallery. Shows how many were saved. */
    fun saveToGallery(files: List<File>, quiet: Boolean = false) {
        val media = files.filter { it.isFile && Storage.isMedia(it.name) }
        if (media.isEmpty()) {
            if (!quiet) android.widget.Toast.makeText(app, "Only photos and videos can go to the Gallery.", android.widget.Toast.LENGTH_SHORT).show()
            return
        }
        scope.launch {
            val ok = withContext(Dispatchers.IO) { media.count { f -> runCatching { Storage.publishToGallery(app, f) }.isSuccess } }
            if (!quiet || ok < media.size) android.widget.Toast.makeText(app,
                if (ok == media.size) "Saved $ok to your Gallery" else "Saved $ok of ${media.size} to your Gallery",
                android.widget.Toast.LENGTH_SHORT).show()
        }
    }

    fun removeShared(files: List<File>) {
        for (f in files) f.deleteRecursively()
        sharedVersion++
    }

    fun startSharing() {
        settings.sharing = true
        if (server == null) {
            try {
                val s = FileServer(identity, settings.deviceName, "android", settings.pin, sharedRoots(), AndroidHost(this),
                    File(app.cacheDir, "uploads"), settings.trustedDevices)
                s.clipboardEnabled = settings.clipboardShare
                val port = s.start()
                server = s
                serverError = null
                discovery.register(settings.deviceName, port, deviceId, identity.fingerprint)
            } catch (e: Exception) {
                serverError = "Couldn't start sharing: ${e.message}"
            }
        }
        updateService()
    }

    fun stopSharing() {
        settings.sharing = false
        discovery.unregister()
        server?.stop()
        server = null
        updateService()
    }

    /** Applies changed settings (name, PIN, folders, clipboard) to the running server. */
    fun applyServerSettings() {
        val s = server ?: return
        s.pin = settings.pin
        s.roots = sharedRoots()
        s.clipboardEnabled = settings.clipboardShare
        if (s.deviceName != settings.deviceName) {
            s.deviceName = settings.deviceName
            discovery.register(settings.deviceName, s.port, deviceId, identity.fingerprint)
        }
        connectedVersion++
    }

    /** Keeps a foreground service running while we share or transfer, so Android doesn't stop us. */
    fun updateService() {
        val needed = server != null || transfers.active > 0 || sync.running
        val i = Intent(app, LocalFilesService::class.java)
        if (needed) {
            runCatching { app.startForegroundService(i) }
        } else {
            app.stopService(i)
        }
        LocalFilesService.refresh(app)
    }

    // ---- signing in to other devices ------------------------------------------------------------

    private val clients = java.util.concurrent.ConcurrentHashMap<String, PeerClient>()

    fun client(peer: PeerInfo): PeerClient? = clients[peer.id]?.takeIf { it.token != null }

    sealed class SignIn {
        data class Ok(val client: PeerClient) : SignIn()
        object NeedPin : SignIn()
        data class Failed(val message: String) : SignIn()
    }

    /** Signs in with the stored device key if we have one; otherwise asks for the PIN. */
    suspend fun connect(peer: PeerInfo): SignIn = withContext(Dispatchers.IO) {
        client(peer)?.let { c -> if (runCatching { c.roots() }.isSuccess) return@withContext SignIn.Ok(c) }
        val key = settings.peerKey(peer.id) ?: return@withContext SignIn.NeedPin
        val c = PeerClient(peer, deviceId, settings.deviceName, key.fingerprint)
        try {
            c.loginDevice(key.deviceKey)
            synchronized(clients) { clients[peer.id] = c }
            SignIn.Ok(c)
        } catch (e: PeerException) {
            if (e.status == 401) { settings.setPeerKey(peer.id, null); SignIn.NeedPin } else SignIn.Failed(e.message ?: "Error")
        } catch (e: Exception) {
            SignIn.Failed(e.message ?: "Couldn't reach ${peer.name}")
        }
    }

    suspend fun login(peer: PeerInfo, pin: String, remember: Boolean): SignIn = withContext(Dispatchers.IO) {
        val c = PeerClient(peer, deviceId, settings.deviceName)
        try {
            val key = c.login(pin, remember)
            if (key != null) settings.setPeerKey(peer.id, PeerKey(c.seenFingerprint ?: "", key))
            synchronized(clients) { clients[peer.id] = c }
            SignIn.Ok(c)
        } catch (e: PeerException) {
            SignIn.Failed(e.message ?: "Error")
        } catch (e: Exception) {
            SignIn.Failed("Couldn't reach ${peer.name}: ${e.message}")
        }
    }

    // ---- staying connected (protocol v2, "Staying connected") ----------------------------------

    /** Peer id → we are signed in and its last check-in worked. */
    val connected = androidx.compose.runtime.mutableStateMapOf<String, Boolean>()
    /** Peer id → why the last check-in failed. */
    val connectErrors = androidx.compose.runtime.mutableStateMapOf<String, String>()
    /** Peer ids whose last /api/roots said clipboard: true. */
    private val clipboardPeers = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    /** Peer ids signed in to this phone's server in the last 45 s. */
    var connectedHere by mutableStateOf<Set<String>>(emptySet())
        private set

    /** Stays signed in to every discovered device that trusts us, checking in every 15 s. */
    private suspend fun stayConnected() {
        while (true) {
            connectedHere = server?.connectedClientIds ?: emptySet()
            for (p in discovery.peers.values.toList()) {
                val c = clients[p.id]
                if (c != null && (c.peer.host != p.host || c.peer.port != p.port)) synchronized(clients) { clients.remove(p.id) }
                if (clients[p.id] == null && settings.peerKey(p.id) == null) { connected.remove(p.id); continue }
                val err: String? = withContext(Dispatchers.IO) {
                    try {
                        val client = clients[p.id]?.takeIf { it.token != null }
                            ?: when (val r = connect(p)) { is SignIn.Ok -> r.client; is SignIn.Failed -> return@withContext r.message; SignIn.NeedPin -> return@withContext "PIN needed" }
                        val roots = try { client.roots() } catch (e: PeerException) {
                            if (e.status != 401) throw e
                            client.token = null
                            when (val r = connect(p)) { is SignIn.Ok -> r.client.roots(); is SignIn.Failed -> return@withContext r.message; SignIn.NeedPin -> return@withContext "PIN needed" }
                        }
                        if (roots.clipboard) clipboardPeers.add(p.id) else clipboardPeers.remove(p.id)
                        null
                    } catch (e: Exception) { e.message ?: "unreachable" }
                }
                val ok = err == null
                if (ok) connectErrors.remove(p.id) else connectErrors[p.id] = err!!
                if (ok) connected[p.id] = true else { connected.remove(p.id); clipboardPeers.remove(p.id) }
            }
            for (id in connected.keys.toList()) if (id !in discovery.peers) connected.remove(id)
            for (id in connectErrors.keys.toList()) if (id !in discovery.peers) connectErrors.remove(id)
            kotlinx.coroutines.delay(15_000)
        }
    }

    // ---- instant clipboard ------------------------------------------------------------------

    /** Text that just arrived from another device, so it isn't sent straight back. */
    @Volatile var lastReceivedClip: String? = null

    private fun onLocalClipboardChanged() {
        if (!settings.clipboardShare) return
        val cm = app.getSystemService(android.content.ClipboardManager::class.java)
        val text = runCatching { cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(app)?.toString() }.getOrNull()
        if (text.isNullOrEmpty() || text == lastReceivedClip || text.length > 1024 * 1024) return
        lastReceivedClip = null
        val targets = clipboardPeers.filter { connected[it] == true }.mapNotNull { clients[it] }
        if (targets.isEmpty()) return
        scope.launchIO { for (c in targets) runCatching { c.setClipboard(text) } }
    }

    fun forgetPeer(peer: PeerInfo) {
        clients.remove(peer.id)?.let { c -> scope.launchIO { c.logout() } }
        settings.setPeerKey(peer.id, null)
        trustedVersion++
    }
}

fun CoroutineScope.launchIO(block: suspend CoroutineScope.() -> Unit) = launch(Dispatchers.IO, block = block)
