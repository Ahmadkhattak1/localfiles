package app.localfiles

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.localfiles.core.SyncEngine
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.UUID

/** Keeps folders on this phone in sync with folders on other devices, every 30 seconds while both are reachable. */
class SyncManager(private val st: AppState) {
    val pairs = mutableStateListOf<SyncPair>()
    /** Pair id → what it's doing right now. */
    val status = mutableStateMapOf<String, String>()
    var running by mutableStateOf(false)
        private set
    private var loop: Job? = null
    private val busy = HashSet<String>()

    fun start() {
        pairs.clear(); pairs.addAll(st.settings.syncPairs)
        if (loop != null) return
        loop = st.scope.launch {
            delay(5_000)
            while (isActive) {
                for (p in pairs.toList()) runPair(p, manual = false)
                delay(30_000)
            }
        }
    }

    private fun save() { st.settings.syncPairs = pairs.toList() }

    fun add(peerId: String, peerName: String, root: String, rootName: String, remotePath: String, localPath: String): SyncPair {
        val p = SyncPair(UUID.randomUUID().toString(), peerId, peerName, root, rootName, remotePath, localPath)
        pairs.add(p); save()
        st.scope.launch { runPair(p, manual = true) }
        return p
    }

    /**
     * Quick sync: makes "LocalFiles Sync/<folder name>" in the device's first writable shared folder and
     * syncs [localPath] with it. Returns null on success, else a message.
     */
    suspend fun quickSync(localPath: String, peer: app.localfiles.core.PeerInfo): String? {
        val client = when (val r = st.connect(peer)) {
            is AppState.SignIn.Ok -> r.client
            AppState.SignIn.NeedPin -> return "Connect to ${peer.name} once with \"Trust this device\" ticked, then try again"
            is AppState.SignIn.Failed -> return r.message
        }
        val name = File(localPath).name.ifEmpty { "Phone" }
        return withContext(Dispatchers.IO) {
            try {
                val root = client.roots().roots.firstOrNull { !it.readOnly } ?: return@withContext "${peer.name} has no shared folder you can write to"
                fun mk(path: String, n: String) {
                    try { client.mkdir(root.id, path, n) } catch (e: app.localfiles.core.PeerException) { if (e.status != 409) throw e }
                }
                mk("", "LocalFiles Sync")
                mk("LocalFiles Sync", name)
                withContext(Dispatchers.Main) {
                    if (pairs.none { it.peerId == peer.id && it.localPath == localPath && it.root == root.id && it.remotePath == "LocalFiles Sync/$name" })
                        add(peer.id, peer.name, root.id, root.name, "LocalFiles Sync/$name", localPath)
                }
                null
            } catch (e: Exception) { e.message ?: "Couldn't set up sync" }
        }
    }

    fun remove(p: SyncPair) {
        pairs.removeAll { it.id == p.id }; save()
        File(st.app.filesDir, "sync/${p.id}.json").delete()
        status.remove(p.id)
    }

    fun syncNow(p: SyncPair) { st.scope.launch { runPair(p, manual = true) } }

    private suspend fun runPair(p: SyncPair, manual: Boolean) {
        if (!busy.add(p.id)) return
        try {
            val peer = st.discovery.peers[p.peerId]
            if (peer == null) { if (manual) status[p.id] = "${p.peerName} isn't on this network right now"; return }
            if (!Storage.hasAllFiles(st.app)) { status[p.id] = "Allow file access in This phone to sync"; return }
            val client = when (val r = st.connect(peer)) {
                is AppState.SignIn.Ok -> r.client
                AppState.SignIn.NeedPin -> { status[p.id] = "Open ${p.peerName} once and sign in with \"Remember\" ticked"; return }
                is AppState.SignIn.Failed -> { status[p.id] = r.message; return }
            }
            status[p.id] = "Syncing…"
            running = true; st.updateService()
            val result = withContext(Dispatchers.IO) {
                runCatching {
                    SyncEngine(client, File(p.localPath), p.root, p.remotePath, File(st.app.filesDir, "sync/${p.id}.json"), p.peerName).run()
                }
            }
            val text = result.fold({ it.toString() + (it.errors.firstOrNull()?.let { e -> ". $e" } ?: "") }, { "Failed: ${it.message}" })
            status[p.id] = text
            val i = pairs.indexOfFirst { it.id == p.id }
            if (i >= 0) { pairs[i] = pairs[i].copy(lastRun = System.currentTimeMillis(), lastResult = text); save() }
            result.getOrNull()?.let { r -> if (r.changed > 0) st.log("Synced ${p.remoteLabel}: $r") }
        } finally {
            busy.remove(p.id)
            running = busy.isNotEmpty()
            st.updateService()
        }
    }
}
