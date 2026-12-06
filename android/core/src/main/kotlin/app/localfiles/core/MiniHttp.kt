package app.localfiles.core

import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.URLDecoder

/** Thrown by handlers to send an error status to the client. */
class HttpError(val status: Int, message: String, val extra: Map<String, Any?> = emptyMap()) : Exception(message)

/** A deliberately small HTTP/1.1 request: enough for the LocalFiles protocol. */
class HttpRequest(
    val method: String,
    val path: String,
    val query: Map<String, String>,
    val headers: Map<String, String>, // lower-case names
    val contentLength: Long,
    val remoteAddress: String,
    val body: LimitedInputStream,
    val keepAlive: Boolean,
) {
    fun q(k: String) = query[k] ?: ""
    fun header(k: String) = headers[k.lowercase()]

    fun json(max: Int = 2 * 1024 * 1024): Map<String, Any?> {
        if (contentLength > max) throw HttpError(400, "Too large")
        return try { Json.obj(String(body.readBytes(), Charsets.UTF_8)) } catch (e: IllegalArgumentException) { throw HttpError(400, "Bad JSON") }
    }

    companion object {
        /** Reads one request head; returns null when the client closed the connection. */
        fun read(input: InputStream, remote: String): HttpRequest? {
            val head = StringBuilder()
            var state = 0
            while (state < 4) {
                val c = input.read()
                if (c < 0) { if (head.isEmpty()) return null else throw IOException("Truncated request") }
                head.append(c.toChar())
                state = when {
                    c == '\r'.code && (state == 0 || state == 2) -> state + 1
                    c == '\n'.code && (state == 1 || state == 3) -> state + 1
                    c == '\r'.code -> 1
                    else -> 0
                }
                if (head.length > 32 * 1024) throw IOException("Headers too large")
            }
            // The head is ASCII apart from rare UTF-8 in header values; re-decode those bytes as UTF-8.
            val text = String(head.toString().toByteArray(Charsets.ISO_8859_1), Charsets.UTF_8)
            val lines = text.split("\r\n")
            val parts = lines[0].split(' ')
            if (parts.size < 3) throw IOException("Bad request line")
            val headers = HashMap<String, String>()
            for (l in lines.drop(1)) {
                val i = l.indexOf(':')
                if (i > 0) headers[l.substring(0, i).trim().lowercase()] = l.substring(i + 1).trim()
            }
            val target = parts[1]
            val qi = target.indexOf('?')
            val path = decode(if (qi < 0) target else target.substring(0, qi), plus = false)
            val query = HashMap<String, String>()
            if (qi >= 0) for (kv in target.substring(qi + 1).split('&')) {
                if (kv.isEmpty()) continue
                val e = kv.indexOf('=')
                query[decode(if (e < 0) kv else kv.substring(0, e))] = if (e < 0) "" else decode(kv.substring(e + 1))
            }
            if (headers["transfer-encoding"]?.contains("chunked", true) == true) throw IOException("Chunked request bodies are not supported")
            val len = headers["content-length"]?.toLongOrNull() ?: 0L
            val keepAlive = !headers["connection"].equals("close", true) && parts[2] != "HTTP/1.0"
            return HttpRequest(parts[0].uppercase(), path, query, headers, len, remote, LimitedInputStream(input, len), keepAlive)
        }

        private fun decode(s: String, plus: Boolean = true): String =
            URLDecoder.decode(if (plus) s else s.replace("+", "%2B"), "UTF-8")
    }
}

object HttpResponse {
    private fun reason(code: Int) = when (code) {
        200 -> "OK"; 206 -> "Partial Content"; 400 -> "Bad Request"; 401 -> "Unauthorized"; 403 -> "Forbidden"
        404 -> "Not Found"; 409 -> "Conflict"; 415 -> "Unsupported Media Type"; 416 -> "Range Not Satisfiable"
        429 -> "Too Many Requests"; else -> "Internal Server Error"
    }

    fun head(out: OutputStream, status: Int, contentType: String, length: Long, extra: List<Pair<String, String>> = emptyList(), keepAlive: Boolean = true) {
        val sb = StringBuilder()
        sb.append("HTTP/1.1 ").append(status).append(' ').append(reason(status)).append("\r\n")
        sb.append("Content-Type: ").append(contentType).append("\r\n")
        sb.append("Content-Length: ").append(length).append("\r\n")
        sb.append("Cache-Control: no-store\r\n")
        sb.append(if (keepAlive) "Connection: keep-alive\r\n" else "Connection: close\r\n")
        for ((k, v) in extra) sb.append(k).append(": ").append(v).append("\r\n")
        sb.append("\r\n")
        out.write(sb.toString().toByteArray(Charsets.UTF_8))
    }

    fun json(out: OutputStream, status: Int, body: Any?, keepAlive: Boolean) {
        val bytes = Json.write(body).toByteArray(Charsets.UTF_8)
        head(out, status, "application/json; charset=utf-8", bytes.size.toLong(), keepAlive = keepAlive)
        out.write(bytes)
        out.flush()
    }
}

/** Exposes exactly [length] bytes of an underlying stream (the request body). */
class LimitedInputStream(private val inner: InputStream, length: Long) : InputStream() {
    var remaining = maxOf(0L, length)
        private set

    override fun read(): Int {
        if (remaining <= 0) return -1
        val c = inner.read()
        if (c >= 0) remaining-- else throw IOException("Connection closed")
        return c
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (remaining <= 0) return -1
        val n = inner.read(b, off, minOf(len.toLong(), remaining).toInt())
        if (n < 0) throw IOException("Connection closed")
        remaining -= n
        return n
    }

    /** Reads and discards what the handler didn't consume, so keep-alive stays in sync. */
    fun drain() {
        val buf = ByteArray(64 * 1024)
        while (remaining > 0 && read(buf) > 0) { /* discard */ }
    }
}
