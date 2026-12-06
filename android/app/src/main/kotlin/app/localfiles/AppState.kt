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
        }
    }

    fun log(m: String) {
        val t = java.text.SimpleDateFormat("HH:mm", java.util.Locale.getDefault()).format(java.util.Date())
        activityLog.add(0, "$t  $m")
        while (activityLog.size > 50) activityLog.removeAt(activityLog.lastIndex)
        connectedVersion++
    }

    // ---- sharing --------------------------------------------------------------------------------

    fun sharedRoots(): List<SharedRoot> {
        val chosen = settings.roots ?: Storage.volumes(app).take(1)
        return chosen.map { SharedRoot(it.id, it.name, File(it.path), it.readOnly) }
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

    private val clients = HashMap<String, PeerClient>()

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

    fun forgetPeer(peer: PeerInfo) {
        clients.remove(peer.id)?.let { c -> scope.launchIO { c.logout() } }
        settings.setPeerKey(peer.id, null)
        trustedVersion++
    }
}

fun CoroutineScope.launchIO(block: suspend CoroutineScope.() -> Unit) = launch(Dispatchers.IO, block = block)
