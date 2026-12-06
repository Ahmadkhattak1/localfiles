package app.localfiles.core

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.Socket
import java.net.URL
import java.net.URLEncoder
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.X509ExtendedTrustManager

open class PeerException(val status: Int, message: String, val body: Map<String, Any?> = emptyMap()) : IOException(message)

/** The server presented a different certificate than the one pinned for this device. */
class IdentityChangedException : PeerException(495, "This device's identity changed. If you reinstalled LocalFiles on it, remove it and sign in again with the PIN.")

/** Thrown when the user cancels a transfer. */
class CancelledException : IOException("Cancelled")

/**
 * Talks to another device's LocalFiles server over TLS (protocol v2). The certificate chain isn't checked;
 * instead the client pins the fingerprint of a trusted device, or records the fingerprint it sees and binds
 * it into the PIN proof.
 */
class PeerClient(
    val peer: PeerInfo,
    val clientId: String,
    val clientName: String,
    pinnedFingerprint: String? = null,
) {
    @Volatile var token: String? = null
    /** Fingerprint of the certificate actually presented on our TLS connections. */
    @Volatile var seenFingerprint: String? = null
        private set
    @Volatile private var pinned: String? = pinnedFingerprint?.ifEmpty { null }
    @Volatile private var mismatch = false

    private val trust = object : X509ExtendedTrustManager() {
        fun check(chain: Array<out X509Certificate>?) {
            val cert = chain?.firstOrNull() ?: throw CertificateException("No certificate")
            val fp = Identity.fingerprintOf(cert)
            val p = pinned
            if (p != null && p != fp) { mismatch = true; throw CertificateException("Fingerprint mismatch") }
            seenFingerprint = fp
        }
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = check(chain)
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = check(chain)
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = check(chain)
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = throw CertificateException()
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = throw CertificateException()
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = throw CertificateException()
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }

    private val sslFactory: SSLSocketFactory =
        SSLContext.getInstance("TLS").apply { init(null, arrayOf(trust), SecureRandom()) }.socketFactory

    fun pin(fingerprint: String) { pinned = fingerprint }

    // ---- plumbing -----------------------------------------------------------------------------

    fun url(pathAndQuery: String) = URL("https", peer.host, peer.port, pathAndQuery)

    fun open(method: String, pathAndQuery: String, auth: Boolean = true, readTimeout: Int = 30_000): HttpsURLConnection {
        val c = url(pathAndQuery).openConnection(java.net.Proxy.NO_PROXY) as HttpsURLConnection
        c.sslSocketFactory = sslFactory
        c.hostnameVerifier = javax.net.ssl.HostnameVerifier { _, _ -> true }
        c.requestMethod = method
        c.connectTimeout = 5_000
        c.readTimeout = readTimeout
        c.useCaches = false
        c.instanceFollowRedirects = false
        if (auth) token?.let { c.setRequestProperty("Authorization", "Bearer $it") }
        return c
    }

    /** Runs [block] mapping a TLS failure caused by a pinned-fingerprint mismatch to [IdentityChangedException]. */
    private inline fun <T> tls(block: () -> T): T {
        try { return block() } catch (e: IOException) {
            if (mismatch && e !is PeerException) throw IdentityChangedException()
            throw e
        }
    }

    private fun readBody(c: HttpURLConnection): String {
        val s = if (c.responseCode >= 400) c.errorStream else c.inputStream
        return s?.use { String(it.readBytes(), Charsets.UTF_8) } ?: ""
    }

    private fun fail(c: HttpURLConnection): Nothing {
        val text = runCatching { readBody(c) }.getOrDefault("")
        val m = runCatching { Json.obj(text) }.getOrDefault(emptyMap())
        throw PeerException(c.responseCode, m.strOrNull("error") ?: "Error ${c.responseCode}", m)
    }

    fun call(method: String, pathAndQuery: String, body: Any? = null, auth: Boolean = true, readTimeout: Int = 30_000): Map<String, Any?> = tls {
        val c = open(method, pathAndQuery, auth, readTimeout)
        try {
            if (body != null) {
                val bytes = Json.write(body).toByteArray(Charsets.UTF_8)
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/json; charset=utf-8")
                c.setFixedLengthStreamingMode(bytes.size)
                c.outputStream.use { it.write(bytes) }
            } else if (method == "POST" || method == "PUT") {
                c.doOutput = true
                c.setFixedLengthStreamingMode(0)
                c.outputStream.close()
            }
            if (c.responseCode != 200) fail(c)
            val text = readBody(c)
            if (text.isEmpty()) emptyMap() else Json.obj(text)
        } catch (e: IOException) {
            c.disconnect(); throw e
        }
    }

    // ---- API ------------------------------------------------------------------------------------

    fun info(): PeerInfo = parseInfo(call("GET", "/api/info", auth = false), peer.host, peer.port, peer.manual, seenFingerprint ?: "")

    /** Signs in with the PIN. With [remember], returns the device key that lets us sign in without it next time. */
    fun login(pin: String, remember: Boolean): String? {
        val nonce = call("GET", "/api/challenge", auth = false).str("nonce")
        val fp = seenFingerprint ?: throw IOException("No TLS fingerprint")
        val r = call("POST", "/api/auth", mapOf(
            "nonce" to nonce, "proof" to Protocol.pinProof(pin, nonce, fp),
            "clientId" to clientId, "clientName" to clientName, "remember" to remember), auth = false)
        token = r.str("token")
        return r.strOrNull("deviceKey")
    }

    /** Signs in as a trusted device. Throws PeerException(401) if the server no longer trusts us. */
    fun loginDevice(deviceKey: String) {
        val nonce = call("GET", "/api/challenge", auth = false).str("nonce")
        val fp = seenFingerprint ?: throw IOException("No TLS fingerprint")
        val r = call("POST", "/api/auth/device", mapOf(
            "nonce" to nonce, "clientId" to clientId, "proof" to Protocol.deviceProof(deviceKey, nonce, fp)), auth = false)
        token = r.str("token")
    }

    fun logout() { runCatching { call("POST", "/api/logout") }; token = null }

    data class Roots(val roots: List<RemoteRoot>, val clipboard: Boolean)

    fun roots(): Roots {
        val j = call("GET", "/api/roots")
        return Roots(j.objs("roots").map { RemoteRoot(it.str("id"), it.str("name"), it.bool("readOnly")) }, j.bool("clipboard"))
    }

    fun list(root: String, path: String): List<RemoteEntry> =
        call("GET", "/api/list" + qs("root" to root, "path" to path)).objs("entries").map(RemoteEntry::from)

    fun search(root: String, path: String, q: String): Pair<List<RemoteEntry>, Boolean> {
        val j = call("GET", "/api/search" + qs("root" to root, "path" to path, "q" to q), readTimeout = 60_000)
        return j.objs("results").map(RemoteEntry::from) to j.bool("truncated")
    }

    fun manifest(root: String, path: String): Pair<List<RemoteEntry>, Boolean> {
        val j = call("GET", "/api/manifest" + qs("root" to root, "path" to path), readTimeout = 120_000)
        return j.objs("entries").map(RemoteEntry::from) to j.bool("truncated")
    }

    fun mkdir(root: String, path: String, name: String): String =
        call("POST", "/api/mkdir" + qs("root" to root, "path" to path, "name" to name)).str("path")

    fun delete(root: String, path: String) { call("POST", "/api/delete" + qs("root" to root, "path" to path)) }

    fun clipboard(): String = call("GET", "/api/clipboard").str("text")
    fun setClipboard(text: String) { call("POST", "/api/clipboard", mapOf("text" to text)) }

    /** JPEG thumbnail bytes, or null if the server can't preview this file. */
    fun thumb(root: String, path: String, size: Int): ByteArray? = tls {
        val c = open("GET", "/api/thumb" + qs("root" to root, "path" to path, "size" to size.toString()))
        when (c.responseCode) {
            200 -> c.inputStream.use { it.readBytes() }
            415, 404 -> { runCatching { c.errorStream?.close() }; null }
            else -> fail(c)
        }
    }

    // ---- transfers ------------------------------------------------------------------------------

    fun interface Progress { fun update(done: Long, total: Long) }

    /**
     * Downloads a remote file to [dest] via "<dest>.lfpart", resuming after dropped connections with
     * Range/If-Range. Returns the file.
     */
    fun download(root: String, path: String, dest: File, progress: Progress? = null, cancelled: () -> Boolean = { false }, retries: Int = 5): File {
        val part = File(dest.path + ".lfpart")
        dest.parentFile?.mkdirs()
        var etag: String? = null
        var attempt = 0
        if (part.exists()) part.delete()
        while (true) {
            if (cancelled()) { part.delete(); throw CancelledException() }
            try {
                downloadOnce(root, path, part, etag, progress, cancelled) { etag = it }
                if (dest.exists()) dest.delete()
                if (!part.renameTo(dest)) { part.copyTo(dest, true); part.delete() }
                return dest
            } catch (e: CancelledException) {
                part.delete(); throw e
            } catch (e: PeerException) {
                part.delete(); throw e
            } catch (e: IOException) {
                if (++attempt > retries) { part.delete(); throw e }
                sleepUnlessCancelled(1000L shl minOf(attempt - 1, 4), cancelled)
            }
        }
    }

    private fun downloadOnce(root: String, path: String, part: File, etag: String?, progress: Progress?, cancelled: () -> Boolean, gotEtag: (String?) -> Unit) = tls {
        val have = if (part.exists()) part.length() else 0L
        val c = open("GET", "/api/file" + qs("root" to root, "path" to path), readTimeout = 60_000)
        if (have > 0 && etag != null) {
            c.setRequestProperty("Range", "bytes=$have-")
            c.setRequestProperty("If-Range", etag)
        }
        try {
            val code = c.responseCode
            if (code != 200 && code != 206) fail(c)
            gotEtag(c.getHeaderField("ETag"))
            val append = code == 206
            val total = if (append) {
                c.getHeaderField("Content-Range")?.substringAfterLast('/')?.toLongOrNull() ?: -1L
            } else c.getHeaderField("Content-Length")?.toLongOrNull() ?: -1L
            RandomAccessFile(part, "rw").use { raf ->
                var done = if (append) have else 0L
                raf.setLength(done)
                raf.seek(done)
                c.inputStream.use { input ->
                    val buf = ByteArray(128 * 1024)
                    var last = 0L
                    while (true) {
                        if (cancelled()) { c.disconnect(); throw CancelledException() }
                        val n = input.read(buf)
                        if (n < 0) break
                        raf.write(buf, 0, n)
                        done += n
                        val now = System.nanoTime()
                        if (now - last > 100_000_000) { progress?.update(done, total); last = now }
                    }
                }
                progress?.update(done, total)
                if (total >= 0 && done != total) throw IOException("Connection closed early")
            }
        } catch (e: IOException) {
            c.disconnect(); throw e
        }
    }

    /**
     * Uploads a file of [size] bytes into the folder root/[dirPath]. [open] returns a stream positioned at the
     * given offset. Small files use one PUT; larger ones a resumable upload session. Returns the final name.
     */
    fun upload(
        root: String, dirPath: String, name: String, size: Long, open: (offset: Long) -> InputStream,
        mtime: Long? = null, overwrite: Boolean = false, progress: Progress? = null, cancelled: () -> Boolean = { false }, retries: Int = 5,
    ): String {
        if (size <= Protocol.SMALL_UPLOAD && !overwrite && mtime == null) {
            var attempt = 0
            while (true) {
                if (cancelled()) throw CancelledException()
                try { return uploadSmall(root, dirPath, name, size, open, progress, cancelled) }
                catch (e: PeerException) { throw e }
                catch (e: CancelledException) { throw e }
                catch (e: IOException) {
                    if (++attempt > retries) throw e
                    sleepUnlessCancelled(1000L shl minOf(attempt - 1, 4), cancelled)
                }
            }
        }
        var id = call("POST", "/api/upload/start", mapOf(
            "root" to root, "path" to dirPath, "name" to name, "size" to size, "mtime" to mtime, "overwrite" to overwrite)).str("id")
        var offset = 0L
        var attempt = 0
        while (true) {
            if (cancelled()) throw CancelledException()
            try {
                val len = minOf(Protocol.CHUNK.toLong(), size - offset)
                val r = putBytes("/api/upload/chunk" + qs("id" to id, "offset" to offset.toString()), len, open(offset), offset, size, progress, cancelled)
                offset = r.long("offset")
                attempt = 0
                if (r.bool("done")) return r.str("name")
            } catch (e: PeerException) {
                when (e.status) {
                    409 -> offset = e.body.long("offset")
                    404 -> {
                        id = call("POST", "/api/upload/start", mapOf(
                            "root" to root, "path" to dirPath, "name" to name, "size" to size, "mtime" to mtime, "overwrite" to overwrite)).str("id")
                        offset = 0
                    }
                    else -> throw e
                }
                if (++attempt > retries) throw e
            } catch (e: CancelledException) {
                throw e
            } catch (e: IOException) {
                if (++attempt > retries) throw e
                sleepUnlessCancelled(1000L shl minOf(attempt - 1, 4), cancelled)
                offset = runCatching { call("GET", "/api/upload/status" + qs("id" to id)).long("offset") }.getOrDefault(offset)
            }
        }
    }

    private fun uploadSmall(root: String, dirPath: String, name: String, size: Long, open: (Long) -> InputStream, progress: Progress?, cancelled: () -> Boolean): String =
        putBytes("/api/upload" + qs("root" to root, "path" to dirPath, "name" to name), size, open(0), 0, size, progress, cancelled).str("name")

    private fun putBytes(pathAndQuery: String, len: Long, input: InputStream, base: Long, total: Long, progress: Progress?, cancelled: () -> Boolean): Map<String, Any?> = tls {
        val c = open("PUT", pathAndQuery, readTimeout = 120_000)
        try {
            c.doOutput = true
            c.setRequestProperty("Content-Type", "application/octet-stream")
            c.setFixedLengthStreamingMode(len)
            input.use { inp ->
                c.outputStream.use { out ->
                    val buf = ByteArray(128 * 1024)
                    var left = len
                    var done = base
                    var last = 0L
                    while (left > 0) {
                        if (cancelled()) { c.disconnect(); throw CancelledException() }
                        val n = inp.read(buf, 0, minOf(buf.size.toLong(), left).toInt())
                        if (n < 0) throw IOException("The file got shorter while sending")
                        out.write(buf, 0, n)
                        left -= n; done += n
                        val now = System.nanoTime()
                        if (now - last > 100_000_000) { progress?.update(done, total); last = now }
                    }
                }
            }
            if (c.responseCode != 200) fail(c)
            progress?.update(base + len, total)
            Json.obj(readBody(c))
        } catch (e: IOException) {
            c.disconnect(); throw e
        }
    }

    private fun sleepUnlessCancelled(ms: Long, cancelled: () -> Boolean) {
        val end = System.currentTimeMillis() + ms
        while (System.currentTimeMillis() < end) {
            if (cancelled()) throw CancelledException()
            Thread.sleep(100)
        }
    }

    companion object {
        fun enc(s: String): String = URLEncoder.encode(s, "UTF-8").replace("+", "%20")
        fun qs(vararg q: Pair<String, String>) = "?" + q.joinToString("&") { "${enc(it.first)}=${enc(it.second)}" }

        fun parseInfo(j: Map<String, Any?>, host: String, port: Int, manual: Boolean, presentedFingerprint: String): PeerInfo {
            if (j.str("app") != Protocol.APP_ID) throw IOException("Not a LocalFiles device")
            if (j.long("protocol") < 2) throw PeerException(426, "That device runs an older LocalFiles. Update it to connect.")
            val features = (j["features"] as? List<*>)?.filterIsInstance<String>() ?: emptyList()
            return PeerInfo(j.str("id"), j.str("name"), j.str("platform"), host, port, presentedFingerprint, manual, features)
        }

        /** Asks host:port for /api/info. Returns null if no LocalFiles v2 device answers. */
        fun probe(host: String, port: Int, timeoutMs: Int = 2000, manual: Boolean = false): PeerInfo? = try {
            val c = PeerClient(PeerInfo("", "", "", host, port), "", "")
            val conn = c.open("GET", "/api/info", auth = false, readTimeout = timeoutMs).apply { connectTimeout = timeoutMs }
            try {
                if (conn.responseCode != 200) null
                else parseInfo(Json.obj(String(conn.inputStream.use { it.readBytes() }, Charsets.UTF_8)), host, port, manual, c.seenFingerprint ?: "")
            } finally { conn.disconnect() }
        } catch (e: Exception) { null }
    }
}
