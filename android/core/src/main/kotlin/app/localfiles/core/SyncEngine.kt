package app.localfiles.core

import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Two-way folder sync between a local folder and a folder on another device (protocol v2, section 9).
 * The client drives it. State remembers, per path, what each side looked like when they last matched,
 * so a change on one side is told apart from a deletion on the other.
 */
class SyncEngine(
    private val client: PeerClient,
    private val localDir: File,
    private val root: String,
    private val remotePath: String,
    private val stateFile: File,
    private val serverName: String,
    private val trash: (File) -> Boolean = { it.deleteRecursively() },
    private val cancelled: () -> Boolean = { false },
) {
    data class Snap(val dir: Boolean, val size: Long, val mtime: Long)
    private data class Rec(val local: Snap, val remote: Snap)

    data class Result(
        var uploaded: Int = 0, var downloaded: Int = 0, var deletedLocal: Int = 0, var deletedRemote: Int = 0,
        var conflicts: Int = 0, val errors: MutableList<String> = mutableListOf(),
    ) {
        val changed get() = uploaded + downloaded + deletedLocal + deletedRemote + conflicts
        override fun toString() = if (changed == 0 && errors.isEmpty()) "Up to date" else buildList {
            if (uploaded > 0) add("$uploaded sent")
            if (downloaded > 0) add("$downloaded received")
            if (deletedLocal + deletedRemote > 0) add("${deletedLocal + deletedRemote} deleted")
            if (conflicts > 0) add("$conflicts conflicts kept as copies")
            if (errors.isNotEmpty()) add("${errors.size} failed")
        }.joinToString(", ")
    }

    private fun skip(name: String) = name.startsWith(".") || name == "node_modules" || name.endsWith(".lfpart")

    private fun same(a: Snap?, b: Snap?): Boolean {
        if (a == null || b == null) return a == b
        if (a.dir != b.dir) return false
        if (a.dir) return true
        return a.size == b.size && Math.abs(a.mtime - b.mtime) <= 2000
    }

    fun localTree(): Map<String, Snap> {
        val out = HashMap<String, Snap>()
        fun walk(d: File, rel: String) {
            for (f in d.listFiles() ?: return) {
                if (skip(f.name)) continue
                val r = Format.joinRel(rel, f.name)
                if (f.isDirectory) { out[r] = Snap(true, 0, 0); walk(f, r) }
                else out[r] = Snap(false, f.length(), f.lastModified())
            }
        }
        walk(localDir, "")
        return out
    }

    fun remoteTree(): Map<String, Snap> {
        val (entries, truncated) = client.manifest(root, remotePath)
        if (truncated) throw PeerException(413, "That folder has too many files to sync (over 100,000)")
        val prefix = if (remotePath.isEmpty()) "" else "$remotePath/"
        return entries.filter { it.path.startsWith(prefix) && it.path.split('/').none(::skip) }
            .associate { it.path.removePrefix(prefix) to Snap(it.dir, it.size, it.mtime ?: 0) }
    }

    private fun loadState(): MutableMap<String, Rec>? {
        if (!stateFile.exists()) return null
        return runCatching {
            val m = Json.obj(stateFile.readText())
            fun snap(x: Any?): Snap { @Suppress("UNCHECKED_CAST") val o = x as Map<String, Any?>; return Snap(o.bool("d"), o.long("s"), o.long("m")) }
            m.objs("paths").associate { it.str("p") to Rec(snap(it["l"]), snap(it["r"])) }.toMutableMap()
        }.getOrNull()
    }

    private fun saveState(state: Map<String, Rec>) {
        fun j(s: Snap) = mapOf("d" to s.dir, "s" to s.size, "m" to s.mtime)
        stateFile.parentFile?.mkdirs()
        val tmp = File(stateFile.path + ".tmp")
        tmp.writeText(Json.write(mapOf("paths" to state.map { (p, r) -> mapOf("p" to p, "l" to j(r.local), "r" to j(r.remote)) })))
        if (!tmp.renameTo(stateFile)) { stateFile.delete(); tmp.renameTo(stateFile) }
    }

    private fun remoteRel(p: String) = Format.joinRel(remotePath, p)
    private fun parentOf(p: String) = p.substringBeforeLast('/', "")

    private fun conflictName(name: String): String {
        val stamp = SimpleDateFormat("yyyy-MM-dd HHmm", Locale.US).format(Date())
        val dot = name.lastIndexOf('.')
        val (stem, ext) = if (dot > 0) name.substring(0, dot) to name.substring(dot) else name to ""
        return "$stem (conflict ${serverName.replace('/', '-')} $stamp)$ext"
    }

    fun run(): Result {
        val res = Result()
        localDir.mkdirs()
        val previous = loadState()
        val first = previous == null
        val state = previous ?: HashMap()
        val local = localTree()
        val remote = remoteTree()
        val done = HashSet<String>() // paths whose new state we know
        val paths = (local.keys + remote.keys + state.keys).sortedBy { it.count { c -> c == '/' } }
        val deleteLocal = ArrayList<String>()
        val deleteRemote = ArrayList<String>()

        fun upload(p: String) {
            val f = File(localDir, p)
            if (f.isDirectory) { runCatching { client.mkdir(root, remoteRel(parentOf(p)), f.name) }.onFailure { if ((it as? PeerException)?.status != 409) throw it } }
            else {
                client.upload(root, remoteRel(parentOf(p)), f.name, f.length(), { off -> f.inputStream().apply { skip(off) } },
                    mtime = f.lastModified(), overwrite = true, cancelled = cancelled)
                res.uploaded++
            }
        }

        fun download(p: String, r: Snap, asName: String? = null) {
            val dest = File(File(localDir, p).parentFile, asName ?: p.substringAfterLast('/'))
            if (r.dir) { dest.mkdirs(); return }
            client.download(root, remoteRel(p), dest, cancelled = cancelled)
            if (r.mtime > 0) dest.setLastModified(r.mtime)
            res.downloaded++
        }

        for (p in paths) {
            if (cancelled()) throw CancelledException()
            val l = local[p]; val r = remote[p]; val s = state[p]
            try {
                when {
                    l == null && r == null -> { state.remove(p) }
                    l != null && r != null && same(l, r) -> done += p
                    s == null || first -> when {
                        // New on one side (or first sync): merge, never delete.
                        r == null -> { upload(p); done += p }
                        l == null -> { download(p, r); done += p }
                        l.dir != r.dir -> res.errors += "$p is a file on one side and a folder on the other"
                        l.dir -> done += p
                        else -> { conflict(p, r, res); done += p }
                    }
                    else -> {
                        val lChanged = !same(l, s.local)
                        val rChanged = !same(r, s.remote)
                        when {
                            l == null && !rChanged -> deleteRemote += p
                            r == null && !lChanged -> deleteLocal += p
                            l == null -> { download(p, r!!); done += p }
                            r == null -> { upload(p); done += p }
                            l.dir != r.dir -> res.errors += "$p is a file on one side and a folder on the other"
                            lChanged && rChanged -> if (l.dir) done += p else { conflict(p, r, res); done += p }
                            lChanged -> { if (!l.dir) upload(p); done += p }
                            rChanged -> { if (!r.dir) download(p, r); done += p }
                            else -> {}
                        }
                    }
                }
            } catch (e: CancelledException) { throw e } catch (e: Exception) {
                res.errors += "$p: ${e.message}"
            }
        }

        // Deletions, deepest first. A folder is only deleted if nothing inside it is being kept.
        for (p in deleteRemote.sortedByDescending { it.length }) {
            if (remote.keys.any { it.startsWith("$p/") && it !in deleteRemote }) continue
            try { client.delete(root, remoteRel(p)); res.deletedRemote++; state.remove(p) }
            catch (e: PeerException) { if (e.status == 404) state.remove(p) else res.errors += "$p: ${e.message}" }
        }
        for (p in deleteLocal.sortedByDescending { it.length }) {
            val f = File(localDir, p)
            if (f.isDirectory && (f.listFiles()?.any { !skip(it.name) && Format.joinRel(p, it.name) !in deleteLocal } == true)) continue
            if (!f.exists() || trash(f)) { res.deletedLocal++; state.remove(p) } else res.errors += "$p: could not delete"
        }

        // Record what both sides look like now, for the paths that finished.
        if (done.isNotEmpty()) {
            val l2 = localTree()
            val r2 = runCatching { remoteTree() }.getOrNull() ?: remote
            for (p in done) {
                val a = l2[p]; val b = r2[p]
                if (a != null && b != null) state[p] = Rec(a, b) else state.remove(p)
            }
            // Conflict copies made this run are new on both sides too.
            for (p in l2.keys) if (p !in state && r2[p] != null && same(l2[p], r2[p])) state[p] = Rec(l2[p]!!, r2[p]!!)
        }
        saveState(state)
        return res
    }

    /** Changed on both sides: download the remote copy under a conflict name, then send both. */
    private fun conflict(p: String, r: Snap, res: Result) {
        val name = p.substringAfterLast('/')
        val cname = conflictName(name)
        val f = File(localDir, p)
        val dest = File(f.parentFile, cname)
        client.download(root, remoteRel(p), dest, cancelled = cancelled)
        if (r.mtime > 0) dest.setLastModified(r.mtime)
        val dir = remoteRel(parentOf(p))
        client.upload(root, dir, name, f.length(), { off -> f.inputStream().apply { skip(off) } }, mtime = f.lastModified(), overwrite = true, cancelled = cancelled)
        client.upload(root, dir, cname, dest.length(), { off -> dest.inputStream().apply { skip(off) } }, mtime = dest.lastModified(), overwrite = true, cancelled = cancelled)
        res.conflicts++
    }
}
