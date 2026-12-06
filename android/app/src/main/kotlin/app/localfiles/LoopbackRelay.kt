package app.localfiles

import app.localfiles.core.HttpRequest
import app.localfiles.core.HttpResponse
import app.localfiles.core.PeerClient
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Lets Android's video player stream a file from another device. The player can't check our pinned TLS
 * fingerprints, so it talks plain HTTP to this relay on 127.0.0.1, which forwards each (ranged) request
 * over the signed-in TLS connection.
 */
class LoopbackRelay {
    private class Target(val client: PeerClient, val root: String, val path: String, val mime: String)

    private val targets = ConcurrentHashMap<String, Target>()
    private val server = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))

    init {
        Thread({
            while (true) {
                val s = try { server.accept() } catch (e: IOException) { break }
                Thread({ handle(s) }, "lf-relay").apply { isDaemon = true }.start()
            }
        }, "lf-relay-accept").apply { isDaemon = true }.start()
    }

    /** Returns a local http:// URL that streams root/path from the device behind [client]. */
    fun url(client: PeerClient, root: String, path: String, mime: String): String {
        val token = UUID.randomUUID().toString()
        targets[token] = Target(client, root, path, mime)
        return "http://127.0.0.1:${server.localPort}/$token"
    }

    fun release(url: String) { targets.remove(url.substringAfterLast('/')) }

    private fun handle(s: Socket) {
        s.use {
            try {
                val req = HttpRequest.read(s.getInputStream().buffered(), "127.0.0.1") ?: return
                val out = s.getOutputStream().buffered(64 * 1024)
                val t = targets[req.path.trimStart('/')]
                if (t == null) { HttpResponse.json(out, 404, mapOf("error" to "Not found"), false); return }
                val c = t.client.open(req.method.takeIf { it == "HEAD" } ?: "GET", "/api/file" + PeerClient.qs("root" to t.root, "path" to t.path), readTimeout = 60_000)
                req.header("range")?.let { c.setRequestProperty("Range", it) }
                val code = c.responseCode
                val headers = mutableListOf("Accept-Ranges" to "bytes")
                c.getHeaderField("Content-Range")?.let { headers += "Content-Range" to it }
                val len = c.getHeaderField("Content-Length")?.toLongOrNull() ?: 0L
                HttpResponse.head(out, code, if (code in 200..299) t.mime else "application/json", len, headers, keepAlive = false)
                if (req.method != "HEAD") {
                    val input = if (code >= 400) c.errorStream else c.inputStream
                    input?.use { it.copyTo(out, 64 * 1024) }
                }
                out.flush()
                c.disconnect()
            } catch (_: Exception) {
                // the player closed the connection (seeking) or the device went away
            }
        }
    }
}
