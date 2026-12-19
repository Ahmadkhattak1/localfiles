package app.localfiles

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableDoubleStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.localfiles.core.CancelledException
import app.localfiles.core.Format
import app.localfiles.core.PeerClient
import app.localfiles.core.PeerInfo
import app.localfiles.core.RemoteEntry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.io.File

class Transfer(val id: Long, val upload: Boolean, val name: String, val peerName: String, val where: String) {
    enum class State { Queued, Running, Done, Failed, Cancelled }

    var state by mutableStateOf(State.Queued)
    var done by mutableLongStateOf(0L)
    var total by mutableLongStateOf(-1L)
    var speed by mutableDoubleStateOf(0.0)
    var error by mutableStateOf<String?>(null)
    var result by mutableStateOf<Uri?>(null)
    @Volatile var cancelled = false
    internal var work: ((Transfer) -> Unit)? = null

    private var sampleAt = 0L
    private var sampleBytes = 0L

    internal fun progress(d: Long, t: Long) {
        val now = System.nanoTime()
        if (sampleAt == 0L) { sampleAt = now; sampleBytes = d }
        else if (now - sampleAt > 1_000_000_000L) {
            val inst = (d - sampleBytes) / ((now - sampleAt) / 1e9)
            speed = if (speed == 0.0) inst else speed * 0.6 + inst * 0.4
            sampleAt = now; sampleBytes = d
        }
        done = d; total = t
    }

    val finished get() = state == State.Done || state == State.Failed || state == State.Cancelled
}

/** Up to 4 transfers at a time (protocol v2, section 7); each resumes by itself after a Wi-Fi drop. */
class Transfers(private val st: AppState) {
    val list = mutableStateListOf<Transfer>()
    var active by mutableIntStateOf(0)
        private set
    private val gate = Semaphore(4)
    private var nextId = 1L
    /** Id the next transfer will get, so a screen can follow the transfers it starts. */
    val upcomingId: Long get() = nextId

    private fun recount() {
        active = list.count { !it.finished }
        st.updateService()
    }

    private fun enqueue(t: Transfer, work: (Transfer) -> Unit) {
        t.work = work
        list.add(0, t)
        recount()
        start(t)
    }

    private fun start(t: Transfer) {
        st.scope.launch {
            gate.withPermit {
                if (t.cancelled) { t.state = Transfer.State.Cancelled; recount(); return@withPermit }
                t.state = Transfer.State.Running
                LocalFilesService.refresh(st.app)
                val err = withContext(Dispatchers.IO) {
                    try { t.work!!(t); null } catch (e: CancelledException) { "cancelled" } catch (e: Exception) { e.message ?: e.toString() }
                }
                t.state = when {
                    err == null -> Transfer.State.Done
                    t.cancelled || err == "cancelled" -> Transfer.State.Cancelled
                    else -> Transfer.State.Failed
                }
                t.error = if (t.state == Transfer.State.Failed) err else null
                recount()
            }
        }
    }

    fun cancel(t: Transfer) {
        t.cancelled = true
        if (t.state == Transfer.State.Queued) t.state = Transfer.State.Cancelled
        recount()
    }

    fun retry(t: Transfer) {
        if (!t.finished || t.state == Transfer.State.Done) return
        t.cancelled = false; t.error = null; t.done = 0; t.state = Transfer.State.Queued
        recount()
        start(t)
    }

    fun clearFinished() { list.removeAll { it.finished }; recount() }

    /** Another device sent a file to this phone: show it in the list as done. */
    fun addReceived(name: String, peerName: String, where: String, size: Long) {
        val t = Transfer(nextId++, upload = false, name = name, peerName = peerName, where = where)
        t.done = size; t.total = size
        t.state = Transfer.State.Done
        list.add(0, t)
    }

    fun open(t: Transfer) {
        val uri = t.result ?: return
        val i = Intent(Intent.ACTION_VIEW).setDataAndType(uri, Storage.mime(t.name))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        try { st.app.startActivity(i) } catch (e: ActivityNotFoundException) {
            Toast.makeText(st.app, "No app on this phone opens ${t.name}. It's in Downloads › LocalFiles.", Toast.LENGTH_LONG).show()
        }
    }

    // ---- downloads ------------------------------------------------------------------------------

    /** Downloads files, and whole folders with their structure, into Downloads/LocalFiles. */
    fun download(client: PeerClient, peer: PeerInfo, root: String, entries: List<RemoteEntry>) {
        for (e in entries) {
            if (!e.dir) { downloadFile(client, peer, root, e, ""); continue }
            st.scope.launch {
                val all = withContext(Dispatchers.IO) {
                    runCatching {
                        if ("manifest" in peer.features) client.manifest(root, e.path).first
                        else walk(client, root, e.path)
                    }
                }.getOrElse { ex ->
                    Toast.makeText(st.app, "Couldn't list ${e.name}: ${ex.message}", Toast.LENGTH_LONG).show(); return@launch
                }
                val base = e.parentPath
                for (f in all) {
                    val rel = f.path.removePrefix(if (base.isEmpty()) "" else "$base/")
                    val sub = rel.substringBeforeLast('/', "")
                    if (f.dir) {
                        if (Storage.hasAllFiles(st.app)) File(Storage.downloadsDir(), rel).mkdirs()
                    } else downloadFile(client, peer, root, f, sub)
                }
                if (all.isEmpty() && Storage.hasAllFiles(st.app)) File(Storage.downloadsDir(), e.name).mkdirs()
            }
        }
    }

    private fun walk(client: PeerClient, root: String, path: String): List<RemoteEntry> {
        val out = ArrayList<RemoteEntry>()
        for (e in client.list(root, path)) {
            if (e.hidden) continue
            out += e
            if (e.dir) out += walk(client, root, e.path)
        }
        return out
    }

    private fun downloadFile(client: PeerClient, peer: PeerInfo, root: String, e: RemoteEntry, subdir: String) {
        val t = Transfer(nextId++, false, e.name, peer.name, if (subdir.isEmpty()) "Downloads › LocalFiles" else "Downloads › LocalFiles › $subdir")
        t.total = e.size
        enqueue(t) { tr ->
            val progress = PeerClient.Progress { d, total -> tr.progress(d, total) }
            if (Storage.hasAllFiles(st.app)) {
                val dir = File(Storage.downloadsDir(), subdir).apply { mkdirs() }
                val dest = Storage.free(dir, e.name)
                client.download(root, e.path, dest, progress, { tr.cancelled })
                e.mtime?.let { dest.setLastModified(it) }
                tr.result = Storage.scan(st.app, dest)
            } else {
                val tmp = File(st.app.cacheDir, "dl/${tr.id}/${e.name}")
                try {
                    client.download(root, e.path, tmp, progress, { tr.cancelled })
                    tr.result = Storage.publishToDownloads(st.app, tmp, subdir, e.name)
                } finally {
                    tmp.parentFile?.deleteRecursively()
                }
            }
        }
    }

    // ---- uploads --------------------------------------------------------------------------------

    /** Sends files (content URIs from the picker or the Share menu) into root/[dirPath]. */
    fun upload(client: PeerClient, peer: PeerInfo, root: String, dirPath: String, uris: List<Uri>) {
        for (uri in uris) {
            val info = Storage.info(st.app, uri)
            uploadOne(client, peer, root, dirPath, uri, info.name, info.size)
        }
    }

    private fun uploadOne(client: PeerClient, peer: PeerInfo, root: String, dirPath: String, uri: Uri, name: String, knownSize: Long?) {
        val where = peer.name + if (dirPath.isEmpty()) "" else " › ${dirPath.replace("/", " › ")}"
        val t = Transfer(nextId++, true, name, peer.name, where)
        t.total = knownSize ?: -1
        enqueue(t) { tr ->
            var source = uri
            var size = knownSize
            var temp: File? = null
            try {
                if (size == null || size < 0) {
                    // Unknown size (some apps don't say): copy it first, since uploads need a length.
                    temp = File(st.app.cacheDir, "up-${tr.id}").also { f ->
                        st.app.contentResolver.openInputStream(uri)!!.use { i -> f.outputStream().use { i.copyTo(it) } }
                    }
                    source = Uri.fromFile(temp); size = temp.length()
                }
                tr.total = size
                client.upload(root, dirPath, name, size, { off -> Storage.openAt(st.app, source, off) },
                    progress = PeerClient.Progress { d, total -> tr.progress(d, total) }, cancelled = { tr.cancelled })
            } finally {
                temp?.delete()
            }
        }
    }

    /** Sends a whole folder picked on this phone, recreating its structure. */
    fun uploadTree(client: PeerClient, peer: PeerInfo, root: String, dirPath: String, tree: Uri, onDone: () -> Unit) {
        st.scope.launch {
            val r = withContext(Dispatchers.IO) {
                runCatching {
                    val (name, items) = Storage.walkTree(st.app, tree)
                    val top = runCatching { client.mkdir(root, dirPath, name) }.getOrElse {
                        // Exists already: send into it.
                        Format.joinRel(dirPath, name)
                    }
                    for (it in items.filter { it.isDir }.sortedBy { it.relDir.count { c -> c == '/' } }) {
                        runCatching { client.mkdir(root, Format.joinRel(top, it.relDir), it.name) }
                    }
                    top to items.filter { !it.isDir }
                }
            }
            r.onSuccess { (top, files) ->
                for (f in files) uploadOne(client, peer, root, Format.joinRel(top, f.relDir), f.uri, f.name, f.size)
                onDone()
            }.onFailure {
                Toast.makeText(st.app, "Couldn't send the folder: ${it.message}", Toast.LENGTH_LONG).show()
            }
        }
    }
}
