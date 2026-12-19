package app.localfiles.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.localfiles.AppState
import app.localfiles.core.PeerClient
import app.localfiles.core.PeerException
import app.localfiles.core.PeerInfo
import app.localfiles.core.RemoteEntry
import app.localfiles.core.RemoteRoot
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** State of one device's file browser. Lives in the back stack so it survives opening a preview. */
class BrowserModel(val st: AppState, val peer: PeerInfo, val client: PeerClient) {
    var roots by mutableStateOf<List<RemoteRoot>>(emptyList())
    var root by mutableStateOf<RemoteRoot?>(null)
    var clipboard by mutableStateOf(false)
    var path by mutableStateOf("")
    var entries by mutableStateOf<List<RemoteEntry>>(emptyList())
    var loading by mutableStateOf(false)
    var error by mutableStateOf<String?>(null)
    var message by mutableStateOf<String?>(null)

    var searching by mutableStateOf(false)
    var query by mutableStateOf("")
    var results by mutableStateOf<List<RemoteEntry>?>(null)
    var truncated by mutableStateOf(false)

    val selection = mutableStateListOf<String>()
    var sort by mutableIntStateOf(st.settings.sortMode)
    var showHidden by mutableStateOf(st.settings.showHidden)

    /** Transfers started from this screen have ids from here on; they show in the bar at the top. */
    var bannerFrom by mutableStateOf<Long?>(null)
    fun bannerItems() = bannerFrom?.let { from -> st.transfers.list.filter { it.id >= from && it.peerName == peer.name }.reversed() }.orEmpty()

    private var job: Job? = null
    val thumbs get() = "thumb" in peer.features
    val writable get() = root?.readOnly == false

    init { loadRoots() }

    private fun fail(e: Throwable) {
        if (e is PeerException && e.status == 401) error = "Signed out by ${peer.name}. Go back and connect again."
        else error = e.message ?: "Something went wrong"
    }

    fun loadRoots() {
        loading = true; error = null
        st.scope.launch {
            runCatching { withContext(Dispatchers.IO) { client.roots() } }
                .onSuccess { r ->
                    roots = r.roots; clipboard = r.clipboard
                    val keep = root?.let { old -> r.roots.firstOrNull { it.id == old.id } }
                    root = keep ?: r.roots.firstOrNull()
                    if (root == null) { loading = false; error = "${peer.name} isn't sharing any folders." } else open(if (keep != null) path else "")
                }
                .onFailure { loading = false; fail(it) }
        }
    }

    fun selectRoot(r: RemoteRoot) { root = r; open("") }

    fun open(p: String) {
        val r = root ?: return
        job?.cancel()
        selection.clear()
        results = null; searching = false; query = ""
        path = p
        loading = true; error = null
        job = st.scope.launch {
            runCatching { withContext(Dispatchers.IO) { client.list(r.id, p) } }
                .onSuccess { entries = it; loading = false }
                .onFailure { loading = false; fail(it) }
        }
    }

    fun refresh() = if (results != null) search() else open(path)

    private var quiet: Job? = null

    /** Re-reads the open folder in the background so files added on the other device show up by themselves. */
    fun quietRefresh() {
        val r = root ?: return
        if (loading || searching || results != null || selection.isNotEmpty() || error != null || quiet?.isActive == true) return
        val p = path
        quiet = st.scope.launch {
            val list = runCatching { withContext(Dispatchers.IO) { client.list(r.id, p) } }.getOrNull() ?: return@launch
            if (root?.id == r.id && path == p && !loading && results == null && list != entries) entries = list
        }
    }

    /** Back: clear selection, close search, then go up a folder. Returns false at the top. */
    fun back(): Boolean {
        when {
            selection.isNotEmpty() -> selection.clear()
            searching || results != null -> { searching = false; results = null; query = "" }
            path.isNotEmpty() -> open(path.substringBeforeLast('/', ""))
            else -> return false
        }
        return true
    }

    fun search() {
        val r = root ?: return
        val q = query.trim()
        if (q.isEmpty()) return
        job?.cancel()
        loading = true; error = null
        job = st.scope.launch {
            runCatching { withContext(Dispatchers.IO) { client.search(r.id, path, q) } }
                .onSuccess { (res, t) -> results = res; truncated = t; loading = false }
                .onFailure { loading = false; fail(it) }
        }
    }

    fun visible(): List<RemoteEntry> {
        val list = (results ?: entries).filter { showHidden || !it.hidden }
        val dirsFirst = compareBy<RemoteEntry> { !it.dir }
        val order = when (sort) {
            1 -> dirsFirst.thenByDescending { it.mtime ?: 0 }
            2 -> dirsFirst.thenByDescending { it.size }
            else -> dirsFirst.thenBy(String.CASE_INSENSITIVE_ORDER) { it.name }
        }
        return list.sortedWith(order)
    }

    fun setSortMode(m: Int) { sort = m; st.settings.sortMode = m }
    fun toggleHidden() { showHidden = !showHidden; st.settings.showHidden = showHidden }

    fun toggle(e: RemoteEntry) { if (e.path in selection) selection.remove(e.path) else selection.add(e.path) }

    fun selected(): List<RemoteEntry> = (results ?: entries).filter { it.path in selection }

    fun download(list: List<RemoteEntry>) {
        val r = root ?: return
        bannerFrom = st.transfers.upcomingId
        st.transfers.download(client, peer, r.id, list)
        selection.clear()
    }

    fun upload(uris: List<Uri>) {
        val r = root ?: return
        bannerFrom = st.transfers.upcomingId
        st.transfers.upload(client, peer, r.id, path, uris)
        refreshWhenDone()
    }

    fun uploadTree(tree: Uri) {
        val r = root ?: return
        bannerFrom = st.transfers.upcomingId
        st.transfers.uploadTree(client, peer, r.id, path, tree) { refreshWhenDone() }
    }

    /** Sends the files that came from the Share menu into this folder. */
    fun sendPending() {
        val uris = st.pendingShare
        st.pendingShare = emptyList()
        if (uris.isNotEmpty()) upload(uris)
    }

    private fun refreshWhenDone() {
        st.scope.launch {
            kotlinx.coroutines.delay(500)
            while (st.transfers.list.any { it.upload && !it.finished }) kotlinx.coroutines.delay(500)
            if (results == null) open(path)
        }
    }

    fun mkdir(name: String) {
        val r = root ?: return
        st.scope.launch {
            runCatching { withContext(Dispatchers.IO) { client.mkdir(r.id, path, name) } }
                .onSuccess { open(path) }
                .onFailure { message = it.message }
        }
    }

    fun delete(list: List<RemoteEntry>) {
        val r = root ?: return
        st.scope.launch {
            val failed = withContext(Dispatchers.IO) {
                list.mapNotNull { e -> runCatching { client.delete(r.id, e.path) }.exceptionOrNull()?.let { "${e.name}: ${it.message}" } }
            }
            selection.clear()
            message = if (failed.isEmpty()) "Deleted ${list.size} item${if (list.size == 1) "" else "s"}" else failed.first()
            refresh()
        }
    }

    fun getClipboard() {
        st.scope.launch {
            runCatching { withContext(Dispatchers.IO) { client.clipboard() } }
                .onSuccess { text ->
                    st.app.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("LocalFiles", text))
                    message = if (text.isEmpty()) "${peer.name}'s clipboard is empty" else "Copied ${peer.name}'s clipboard"
                }
                .onFailure { message = it.message }
        }
    }

    fun sendClipboard() {
        val cm = st.app.getSystemService(ClipboardManager::class.java)
        val text = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(st.app)?.toString()
        if (text.isNullOrEmpty()) { message = "Your clipboard has no text"; return }
        st.scope.launch {
            runCatching { withContext(Dispatchers.IO) { client.setClipboard(text) } }
                .onSuccess { message = "Sent your clipboard to ${peer.name}" }
                .onFailure { message = it.message }
        }
    }

    fun syncHere(localPath: String) {
        val r = root ?: return
        st.sync.add(peer.id, peer.name, r.id, r.name, path, localPath)
        message = "Syncing this folder with $localPath"
    }
}
