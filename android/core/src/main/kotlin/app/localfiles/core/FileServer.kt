package app.localfiles.core

import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.io.RandomAccessFile
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.SecureRandom
import java.text.SimpleDateFormat
import java.util.ArrayDeque
import java.util.Base64
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

data class ConnectedClient(val id: String?, val name: String, val address: String)

data class SharedRoot(val id: String, val name: String, val dir: File, val readOnly: Boolean = false)

data class TrustedDevice(val clientId: String, val clientName: String, val deviceKey: String, val addedAt: Long, val lastSeen: Long) {
    fun toJson() = mapOf("clientId" to clientId, "clientName" to clientName, "deviceKey" to deviceKey, "addedAt" to addedAt, "lastSeen" to lastSeen)
    companion object {
        fun from(m: Map<String, Any?>) = TrustedDevice(m.str("clientId"), m.str("clientName"), m.str("deviceKey"), m.long("addedAt"), m.long("lastSeen"))
    }
}

/** Platform hooks the server needs: thumbnails, clipboard, trash, persistence and activity. */
interface ServerHost {
    /** JPEG bytes no larger than size×size, or null if this file can't be previewed. */
    fun thumbnail(file: File, size: Int): ByteArray? = null
    /** The clipboard text, "" when it holds no text, or null when the app can't read it right now. */
    fun readClipboard(): String? = null
    fun writeClipboard(text: String): Boolean = false
    /** Moves to the trash where the platform has one, else deletes. */
    fun trash(file: File): Boolean = file.deleteRecursively()
    fun trustedDevicesChanged(devices: List<TrustedDevice>) {}
    fun activity(message: String) {}
    /** Another device sent [file] here; it is saved. */
    fun received(clientName: String, file: File) {}
}

/** Serves this device's shared folders to other LocalFiles devices, over TLS (protocol v2). */
class FileServer(
    val identity: Identity,
    @Volatile var deviceName: String,
    val platform: String,
    pin: String,
    @Volatile var roots: List<SharedRoot>,
    private val host: ServerHost,
    private val tempDir: File,
    trusted: List<TrustedDevice> = emptyList(),
) {
    private class Session(val clientName: String, val address: String, val clientId: String?, val viaDevice: Boolean) {
        @Volatile var lastSeen = System.currentTimeMillis()
    }
    private class UploadSession(
        val id: String, val root: SharedRoot, val dirRel: String, val name: String, val size: Long,
        val mtime: Long?, val overwrite: Boolean, val temp: File,
    ) { @Volatile var offset = 0L; @Volatile var touched = System.currentTimeMillis() }

    private val random = SecureRandom()
    private val nonces = ConcurrentHashMap<String, Long>()
    private val sessions = ConcurrentHashMap<String, Session>()
    private val failures = ConcurrentHashMap<String, Int>()
    private val lockedUntil = ConcurrentHashMap<String, Long>()
    private val uploads = ConcurrentHashMap<String, UploadSession>()
    private val trustedDevices = ConcurrentHashMap<String, TrustedDevice>().apply { trusted.forEach { put(it.clientId, it) } }
    private val pool = Executors.newCachedThreadPool { r -> Thread(r, "lf-conn").apply { isDaemon = true } }
    private val sockets = ConcurrentHashMap.newKeySet<Socket>()
    private var listener: ServerSocket? = null
    private val running = AtomicBoolean(false)

    @Volatile var pin: String = pin
        set(value) {
            if (value != field) {
                field = value
                // Changing the PIN signs out PIN sessions; trusted devices stay.
                sessions.entries.removeIf { !it.value.viaDevice }
            }
        }
    @Volatile var clipboardEnabled = false
    val port: Int get() = listener?.localPort ?: 0
    val isRunning get() = running.get()

    val trusted: List<TrustedDevice> get() = trustedDevices.values.sortedBy { it.clientName.lowercase() }
    private fun recent() = sessions.values.filter { System.currentTimeMillis() - it.lastSeen < 45_000 }
    /** Clients that made a signed-in request in the last 45 seconds. */
    val connectedClients: List<String> get() = recent().map { "${it.clientName} (${it.address})" }.distinct()
    /** Device ids of those clients, so the UI can show "Connected to this device". */
    val connectedClientIds: Set<String> get() = recent().mapNotNull { it.clientId }.toSet()
    /** Devices signed in here recently, one entry per device. */
    val connectedList: List<ConnectedClient> get() = recent().map { ConnectedClient(it.clientId, it.clientName, it.address) }.distinctBy { it.id ?: "${it.name}@${it.address}" }

    fun removeTrusted(clientId: String) {
        trustedDevices.remove(clientId)
        sessions.entries.removeIf { it.value.clientId == clientId && it.value.viaDevice }
        host.trustedDevicesChanged(trusted)
    }

    fun removeAllTrusted() {
        trustedDevices.clear()
        sessions.entries.removeIf { it.value.viaDevice }
        host.trustedDevicesChanged(trusted)
    }

    /** Starts listening on [port], or any free port if it is taken. Returns the port. */
    @Synchronized
    fun start(port: Int = Protocol.DEFAULT_PORT): Int {
        listener?.let { return it.localPort }
        val factory = identity.serverContext().serverSocketFactory
        val l = try {
            (factory.createServerSocket() as SSLServerSocket).apply { reuseAddress = true; bind(InetSocketAddress(port), 64) }
        } catch (e: IOException) {
            (factory.createServerSocket() as SSLServerSocket).apply { reuseAddress = true; bind(InetSocketAddress(0), 64) }
        }
        l.enabledProtocols = l.supportedProtocols.filter { it == "TLSv1.2" || it == "TLSv1.3" }.toTypedArray()
        listener = l
        running.set(true)
        Thread({ acceptLoop(l) }, "lf-accept").apply { isDaemon = true }.start()
        return l.localPort
    }

    @Synchronized
    fun stop() {
        running.set(false)
        runCatching { listener?.close() }
        listener = null
        sockets.forEach { runCatching { it.close() } }
        sockets.clear()
        sessions.clear()
    }

    private fun acceptLoop(l: ServerSocket) {
        while (running.get()) {
            val s = try { l.accept() } catch (e: IOException) { break }
            pool.execute { handleConnection(s as SSLSocket) }
        }
    }

    private fun handleConnection(s: SSLSocket) {
        sockets.add(s)
        try {
            s.use {
                s.tcpNoDelay = true
                s.soTimeout = 60_000
                s.startHandshake()
                val remote = s.inetAddress?.hostAddress ?: "?"
                val input = s.inputStream.buffered(64 * 1024)
                val out = s.outputStream.buffered(64 * 1024)
                while (running.get()) {
                    val req = HttpRequest.read(input, remote) ?: return
                    val ok = handle(req, out)
                    out.flush()
                    if (!ok || !req.keepAlive) return
                    req.body.drain()
                }
            }
        } catch (_: Exception) {
            // connection dropped or bad TLS client
        } finally {
            sockets.remove(s)
        }
    }

    private fun log(m: String) = runCatching { host.activity(m) }

    /** Returns false if the connection must be closed (a failed streaming response). */
    private fun handle(req: HttpRequest, out: OutputStream): Boolean {
        try {
            when (req.method to req.path) {
                "GET" to "/api/info" -> return json(out, req, mapOf(
                    "app" to Protocol.APP_ID, "protocol" to Protocol.VERSION, "id" to identity.deviceId, "name" to deviceName,
                    "platform" to platform, "fingerprint" to identity.fingerprint, "features" to Protocol.FEATURES))
                "GET" to "/api/challenge" -> return challenge(out, req)
                "POST" to "/api/auth" -> return auth(out, req)
                "POST" to "/api/auth/device" -> return authDevice(out, req)
            }
            val session = authorize(req)
            return when (req.method to req.path) {
                "GET" to "/api/roots" -> json(out, req, mapOf(
                    "roots" to roots.map { mapOf("id" to it.id, "name" to it.name, "readOnly" to it.readOnly) },
                    "clipboard" to clipboardEnabled))
                "GET" to "/api/list" -> list(out, req)
                "GET" to "/api/search" -> search(out, req)
                "GET" to "/api/manifest" -> manifest(out, req)
                "GET" to "/api/file", "HEAD" to "/api/file" -> download(out, req, session)
                "GET" to "/api/thumb" -> thumb(out, req)
                "PUT" to "/api/upload" -> upload(out, req, session)
                "POST" to "/api/upload/start" -> uploadStart(out, req)
                "PUT" to "/api/upload/chunk" -> uploadChunk(out, req, session)
                "GET" to "/api/upload/status" -> uploadStatus(out, req)
                "POST" to "/api/mkdir" -> mkdir(out, req)
                "POST" to "/api/delete" -> delete(out, req, session)
                "GET" to "/api/clipboard" -> clipboardGet(out, req)
                "POST" to "/api/clipboard" -> clipboardSet(out, req)
                "POST" to "/api/logout" -> {
                    sessions.entries.removeIf { it.value === session }
                    json(out, req, mapOf("ok" to true))
                }
                else -> throw HttpError(404, "Not found")
            }
        } catch (e: HttpError) {
            return json(out, req, mapOf("error" to e.message) + e.extra, e.status)
        } catch (e: SecurityException) {
            return json(out, req, mapOf("error" to "Permission denied"), 403)
        } catch (e: SocketException) {
            return false
        } catch (e: IOException) {
            return runCatching { json(out, req, mapOf("error" to (e.message ?: "I/O error")), 500) }.getOrDefault(false)
        }
    }

    private fun json(out: OutputStream, req: HttpRequest, body: Any?, status: Int = 200): Boolean {
        HttpResponse.json(out, status, body, req.keepAlive)
        return true
    }

    // ---- auth -------------------------------------------------------------------------------

    private fun token(bytes: Int): String {
        val b = ByteArray(bytes).also { random.nextBytes(it) }
        return Base64.getUrlEncoder().withoutPadding().encodeToString(b)
    }

    private fun challenge(out: OutputStream, req: HttpRequest): Boolean {
        val now = System.currentTimeMillis()
        nonces.entries.removeIf { now - it.value > 120_000 }
        val nonce = token(16)
        nonces[nonce] = now
        return json(out, req, mapOf("nonce" to nonce))
    }

    private fun takeNonce(nonce: String): Boolean {
        val t = nonces.remove(nonce) ?: return false
        return System.currentTimeMillis() - t <= 120_000
    }

    private fun checkLock(ip: String) {
        val until = lockedUntil[ip] ?: return
        val left = until - System.currentTimeMillis()
        if (left > 0) throw HttpError(429, "Too many wrong PINs. Try again in ${left / 1000 + 1} s.")
    }

    private fun failed(ip: String, who: String) {
        val n = failures.merge(ip, 1, Int::plus)!!
        if (n >= 5) {
            val secs = minOf(3600L, 30L shl minOf(n - 5, 7))
            lockedUntil[ip] = System.currentTimeMillis() + secs * 1000
        }
        log("Wrong PIN from $who")
    }

    private fun auth(out: OutputStream, req: HttpRequest): Boolean {
        val ip = req.remoteAddress
        checkLock(ip)
        val m = req.json(64 * 1024)
        val nonce = m.str("nonce")
        val clientName = m.str("clientName").trim().ifEmpty { ip }
        val clientId = m.str("clientId").trim()
        if (!takeNonce(nonce)) throw HttpError(400, "Challenge expired, try again")
        val expected = Protocol.pinProof(pin, nonce, identity.fingerprint)
        if (!Protocol.constantTimeEquals(m.str("proof"), expected)) {
            failed(ip, clientName)
            throw HttpError(401, "Wrong PIN")
        }
        failures.remove(ip)
        val tok = token(32)
        sessions[tok] = Session(clientName, ip, clientId.ifEmpty { null }, viaDevice = false)
        val body = HashMap<String, Any?>()
        body["token"] = tok
        if (m.bool("remember") && clientId.isNotEmpty()) {
            val key = ByteArray(32).also { random.nextBytes(it) }.hex()
            val now = System.currentTimeMillis()
            trustedDevices[clientId] = TrustedDevice(clientId, clientName, key, now, now)
            host.trustedDevicesChanged(trusted)
            body["deviceKey"] = key
        }
        log("$clientName connected")
        return json(out, req, body)
    }

    private fun authDevice(out: OutputStream, req: HttpRequest): Boolean {
        val ip = req.remoteAddress
        checkLock(ip)
        val m = req.json(64 * 1024)
        val nonce = m.str("nonce")
        val clientId = m.str("clientId")
        if (!takeNonce(nonce)) throw HttpError(400, "Challenge expired, try again")
        val dev = trustedDevices[clientId] ?: throw HttpError(401, "Not a trusted device")
        if (!Protocol.constantTimeEquals(m.str("proof"), Protocol.deviceProof(dev.deviceKey, nonce, identity.fingerprint))) {
            failed(ip, dev.clientName)
            throw HttpError(401, "Not a trusted device")
        }
        failures.remove(ip)
        trustedDevices[clientId] = dev.copy(lastSeen = System.currentTimeMillis())
        host.trustedDevicesChanged(trusted)
        val tok = token(32)
        sessions[tok] = Session(dev.clientName, ip, clientId, viaDevice = true)
        log("${dev.clientName} connected")
        return json(out, req, mapOf("token" to tok))
    }

    private fun authorize(req: HttpRequest): Session {
        val a = req.header("authorization")
        val tok = if (a != null && a.startsWith("Bearer ")) a.substring(7) else req.query["t"]
        val s = tok?.let { sessions[it] } ?: throw HttpError(401, "PIN required")
        s.lastSeen = System.currentTimeMillis()
        return s
    }

    // ---- path safety --------------------------------------------------------------------------

    private fun root(req: HttpRequest, id: String = req.q("root")): SharedRoot =
        roots.firstOrNull { it.id == id } ?: throw HttpError(404, "Shared folder not found")

    private fun writable(r: SharedRoot) { if (r.readOnly) throw HttpError(403, "This folder is read-only") }

    /** Maps a client relative path to a file inside the root, refusing escapes. */
    fun resolve(root: SharedRoot, rel: String, mustExist: Boolean = true): File {
        val parts = rel.split('/', '\\').filter { it.isNotEmpty() }
        for (p in parts) if (p == "." || p == ".." || p.contains('\u0000')) throw HttpError(400, "Invalid path")
        val abs = parts.fold(root.dir) { f, p -> File(f, p) }
        var probe: File? = abs
        while (probe != null && !probe.exists()) {
            if (mustExist) throw HttpError(404, "Not found")
            probe = probe.parentFile
        }
        val rootReal = root.dir.canonicalFile
        val real = (probe ?: root.dir).canonicalFile
        if (!isWithin(rootReal, real)) throw HttpError(403, "Outside shared folder")
        return abs
    }

    private fun isWithin(root: File, f: File): Boolean {
        val r = root.path.trimEnd(File.separatorChar)
        val p = f.path.trimEnd(File.separatorChar)
        return p == r || p.startsWith(r + File.separator) || r.isEmpty()
    }

    private fun relOf(root: SharedRoot, f: File): String {
        val r = root.dir.path.trimEnd(File.separatorChar)
        return f.path.removePrefix(r).trimStart(File.separatorChar).replace(File.separatorChar, '/')
    }

    private fun entry(root: SharedRoot, f: File): RemoteEntry? {
        val dir = f.isDirectory
        if (!dir && !f.exists()) return null
        return RemoteEntry(f.name, relOf(root, f), dir, if (dir) 0 else f.length(), f.lastModified().takeIf { it > 0 })
    }

    // ---- browsing ------------------------------------------------------------------------------

    private fun list(out: OutputStream, req: HttpRequest): Boolean {
        val r = root(req)
        val dir = resolve(r, req.q("path"))
        if (!dir.isDirectory) throw HttpError(404, "Not a folder")
        val entries = (dir.listFiles() ?: throw HttpError(403, "Permission denied")).mapNotNull { entry(r, it)?.toJson() }
        return json(out, req, mapOf("entries" to entries))
    }

    private fun isLink(f: File) = runCatching { Files.isSymbolicLink(f.toPath()) }.getOrDefault(false)

    private fun search(out: OutputStream, req: HttpRequest): Boolean {
        val r = root(req)
        val start = resolve(r, req.q("path"))
        val term = req.q("q").trim()
        if (term.isEmpty()) throw HttpError(400, "Empty search")
        val limit = req.q("limit").toIntOrNull()?.coerceIn(1, 5000) ?: 300
        val deadline = System.currentTimeMillis() + 10_000
        val results = ArrayList<Map<String, Any?>>()
        val queue = ArrayDeque<File>().apply { add(start) }
        var truncated = false
        outer@ while (queue.isNotEmpty()) {
            val items = queue.poll()?.listFiles() ?: continue
            for (f in items) {
                if (f.name.contains(term, ignoreCase = true)) entry(r, f)?.let { results.add(it.toJson()) }
                if (f.isDirectory && !f.name.startsWith(".") && f.name != "node_modules" && !isLink(f)) queue.add(f)
                if (results.size >= limit || System.currentTimeMillis() > deadline) { truncated = true; break@outer }
            }
        }
        return json(out, req, mapOf("results" to results, "truncated" to truncated))
    }

    private fun manifest(out: OutputStream, req: HttpRequest): Boolean {
        val r = root(req)
        val start = resolve(r, req.q("path"))
        if (!start.isDirectory) throw HttpError(404, "Not a folder")
        val results = ArrayList<Map<String, Any?>>()
        val stack = ArrayDeque<File>().apply { add(start) }
        var truncated = false
        outer@ while (stack.isNotEmpty()) {
            val items = stack.pop().listFiles() ?: continue
            for (f in items) {
                if (f.name.startsWith(".") || f.name == "node_modules" || f.name.endsWith(".lfpart")) continue
                entry(r, f)?.let { results.add(it.toJson()) }
                if (f.isDirectory && !isLink(f)) stack.push(f)
                if (results.size >= 100_000) { truncated = true; break@outer }
            }
        }
        return json(out, req, mapOf("entries" to results, "truncated" to truncated))
    }

    // ---- downloads ----------------------------------------------------------------------------

    private val httpDate = ThreadLocal.withInitial {
        SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss 'GMT'", Locale.US).apply { timeZone = TimeZone.getTimeZone("GMT") }
    }

    private fun download(out: OutputStream, req: HttpRequest, session: Session): Boolean {
        val r = root(req)
        val f = resolve(r, req.q("path"))
        if (!f.isFile) throw HttpError(404, "Not a file")
        RandomAccessFile(f, "r").use { raf ->
            val size = raf.length()
            val mtime = f.lastModified()
            val etag = "\"$size-$mtime\""
            var start = 0L
            var end = size - 1
            var status = 200
            val range = req.header("range")
            val ifRange = req.header("if-range")
            if (range != null && (ifRange == null || ifRange == etag)) {
                val m = Regex("""^bytes=(\d*)-(\d*)$""").find(range.trim())
                if (m != null) {
                    val (a, b) = m.destructured
                    if (a.isEmpty() && b.isNotEmpty()) { start = maxOf(0, size - b.toLong()) }
                    else if (a.isNotEmpty()) { start = a.toLong(); if (b.isNotEmpty()) end = minOf(b.toLong(), size - 1) }
                    if (start >= size || start > end) {
                        HttpResponse.head(out, 416, "application/json; charset=utf-8", 0, listOf("Content-Range" to "bytes */$size"), req.keepAlive)
                        return true
                    }
                    status = 206
                }
            }
            val len = if (size == 0L) 0 else end - start + 1
            val headers = mutableListOf(
                "Accept-Ranges" to "bytes",
                "ETag" to etag,
                "Last-Modified" to httpDate.get()!!.format(Date(mtime)),
                "Content-Disposition" to "attachment; filename*=UTF-8''" + java.net.URLEncoder.encode(f.name, "UTF-8").replace("+", "%20"),
            )
            if (status == 206) headers += "Content-Range" to "bytes $start-$end/$size"
            HttpResponse.head(out, status, "application/octet-stream", len, headers, req.keepAlive)
            if (req.method == "HEAD") return true
            if (start == 0L && status == 200) log("${session.clientName} is downloading ${f.name}")
            return try {
                raf.seek(start)
                val buf = ByteArray(64 * 1024)
                var left = len
                while (left > 0) {
                    val n = raf.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                    if (n < 0) break
                    out.write(buf, 0, n)
                    left -= n
                }
                out.flush()
                left == 0L
            } catch (e: IOException) { false } // headers already sent: drop the connection
        }
    }

    private fun thumb(out: OutputStream, req: HttpRequest): Boolean {
        val r = root(req)
        val f = resolve(r, req.q("path"))
        if (!f.isFile) throw HttpError(404, "Not a file")
        val size = (req.q("size").toIntOrNull() ?: 256).coerceIn(16, 1024)
        val bytes = try { host.thumbnail(f, size) } catch (e: Throwable) { null } ?: throw HttpError(415, "No preview for this file")
        HttpResponse.head(out, 200, "image/jpeg", bytes.size.toLong(), keepAlive = req.keepAlive)
        out.write(bytes)
        return true
    }

    // ---- uploads ------------------------------------------------------------------------------

    private fun checkName(name: String) {
        if (name.isEmpty() || name == "." || name == ".." || name.any { it == '/' || it == '\\' || it == '\u0000' })
            throw HttpError(400, "Invalid name")
    }

    private fun place(temp: File, dir: File, name: String, overwrite: Boolean, mtime: Long?): File {
        val target = if (overwrite) File(dir, name) else File(dir, Format.freeName(name) { File(dir, it).exists() })
        if (overwrite && target.isDirectory) throw HttpError(409, "A folder with that name exists")
        try {
            Files.move(temp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        } catch (e: Exception) {
            // Different file systems (the app's temp folder vs shared storage): copy, then remove the temp file.
            temp.inputStream().use { i -> target.outputStream().use { o -> i.copyTo(o, 64 * 1024) } }
            temp.delete()
        }
        if (mtime != null && mtime > 0) target.setLastModified(mtime)
        return target
    }

    private fun newTemp(): File { tempDir.mkdirs(); return File(tempDir, "up-" + token(12) + ".lfpart") }

    private fun upload(out: OutputStream, req: HttpRequest, session: Session): Boolean {
        val r = root(req)
        writable(r)
        val name = req.q("name").trim()
        checkName(name)
        val dir = resolve(r, req.q("path"))
        if (!dir.isDirectory) throw HttpError(404, "Folder not found")
        val temp = newTemp()
        try {
            temp.outputStream().buffered(64 * 1024).use { req.body.copyTo(it, 64 * 1024) }
            if (temp.length() != req.contentLength) throw HttpError(400, "Upload incomplete")
            val target = place(temp, dir, name, overwrite = false, mtime = null)
            log("${session.clientName} sent you ${target.name}")
            runCatching { host.received(session.clientName, target) }
            return json(out, req, mapOf("name" to target.name, "path" to relOf(r, target)))
        } finally {
            temp.delete()
        }
    }

    private fun expireUploads() {
        val now = System.currentTimeMillis()
        uploads.values.filter { now - it.touched > 24 * 3_600_000L }.forEach { uploads.remove(it.id); it.temp.delete() }
    }

    private fun uploadStart(out: OutputStream, req: HttpRequest): Boolean {
        expireUploads()
        val m = req.json(64 * 1024)
        val r = root(req, m.str("root"))
        writable(r)
        val name = m.str("name").trim()
        checkName(name)
        val dirRel = m.str("path")
        val dir = resolve(r, dirRel)
        if (!dir.isDirectory) throw HttpError(404, "Folder not found")
        val size = m.long("size")
        if (size < 0) throw HttpError(400, "Bad size")
        val id = token(16)
        val s = UploadSession(id, r, dirRel, name, size, m.longOrNull("mtime"), m.bool("overwrite"), newTemp())
        s.temp.writeBytes(ByteArray(0))
        uploads[id] = s
        return json(out, req, mapOf("id" to id, "offset" to 0L))
    }

    private fun uploadChunk(out: OutputStream, req: HttpRequest, session: Session): Boolean {
        val s = uploads[req.q("id")] ?: throw HttpError(404, "Upload not found")
        synchronized(s) {
            val offset = req.q("offset").toLongOrNull() ?: throw HttpError(400, "Bad offset")
            if (offset != s.offset) throw HttpError(409, "Wrong offset", mapOf("offset" to s.offset))
            if (req.contentLength > 64L * 1024 * 1024) throw HttpError(400, "Chunk too large")
            if (offset + req.contentLength > s.size) throw HttpError(400, "Chunk past end of file")
            s.touched = System.currentTimeMillis()
            RandomAccessFile(s.temp, "rw").use { raf ->
                raf.setLength(offset)
                raf.seek(offset)
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = req.body.read(buf)
                    if (n < 0) break
                    raf.write(buf, 0, n)
                    s.offset += n
                }
            }
            if (s.offset < s.size) return json(out, req, mapOf("offset" to s.offset, "done" to false))
            uploads.remove(s.id)
            val dir = resolve(s.root, s.dirRel)
            val target = place(s.temp, dir, s.name, s.overwrite, s.mtime)
            log("${session.clientName} sent you ${target.name}")
            runCatching { host.received(session.clientName, target) }
            return json(out, req, mapOf("offset" to s.offset, "done" to true, "name" to target.name, "path" to relOf(s.root, target)))
        }
    }

    private fun uploadStatus(out: OutputStream, req: HttpRequest): Boolean {
        val s = uploads[req.q("id")] ?: throw HttpError(404, "Upload not found")
        return json(out, req, mapOf("offset" to s.offset, "size" to s.size))
    }

    private fun mkdir(out: OutputStream, req: HttpRequest): Boolean {
        val r = root(req)
        writable(r)
        val name = req.q("name").trim()
        checkName(name)
        val dir = resolve(r, req.q("path"))
        val target = File(dir, name)
        if (target.exists()) throw HttpError(409, "Already exists")
        if (!target.mkdirs()) throw HttpError(403, "Could not create the folder")
        return json(out, req, mapOf("path" to relOf(r, target)))
    }

    private fun delete(out: OutputStream, req: HttpRequest, session: Session): Boolean {
        val r = root(req)
        writable(r)
        if (req.q("path").split('/').none { it.isNotEmpty() }) throw HttpError(400, "Can't delete the shared folder itself")
        val f = resolve(r, req.q("path"))
        if (!host.trash(f)) throw HttpError(403, "Could not delete")
        log("${session.clientName} deleted ${f.name}")
        return json(out, req, mapOf("ok" to true))
    }

    // ---- clipboard ----------------------------------------------------------------------------

    private fun clipboardGet(out: OutputStream, req: HttpRequest): Boolean {
        if (!clipboardEnabled) throw HttpError(403, "Clipboard sharing is off on this device")
        val text = host.readClipboard() ?: throw HttpError(409, "Open LocalFiles on the Android device to use its clipboard")
        return json(out, req, mapOf("text" to text, "updatedAt" to System.currentTimeMillis()))
    }

    private fun clipboardSet(out: OutputStream, req: HttpRequest): Boolean {
        if (!clipboardEnabled) throw HttpError(403, "Clipboard sharing is off on this device")
        val m = req.json(1024 * 1024 + 1024)
        val text = m.str("text")
        if (text.length > 1024 * 1024) throw HttpError(400, "Too large")
        if (!host.writeClipboard(text)) throw HttpError(409, "Open LocalFiles on the Android device to use its clipboard")
        log("Clipboard received")
        return json(out, req, mapOf("ok" to true))
    }
}
