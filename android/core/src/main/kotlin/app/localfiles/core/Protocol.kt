package app.localfiles.core

import java.util.Locale
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** Wire protocol v2 constants shared by every LocalFiles app (see docs/PROTOCOL.md). */
object Protocol {
    const val APP_ID = "localfiles"
    const val VERSION = 2
    const val DEFAULT_PORT = 47862
    const val SERVICE_TYPE = "_localfiles._tcp"
    const val SMALL_UPLOAD = 8L * 1024 * 1024
    const val CHUNK = 8 * 1024 * 1024
    val FEATURES = listOf("resume", "thumb", "clipboard", "delete", "manifest")

    fun hmac(key: String, msg: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        return mac.doFinal(msg.toByteArray(Charsets.UTF_8)).hex()
    }

    fun pinProof(pin: String, nonce: String, serverFingerprint: String) = hmac(pin, "lf2|$nonce|$serverFingerprint")
    fun deviceProof(deviceKey: String, nonce: String, serverFingerprint: String) = hmac(deviceKey, "lf2-device|$nonce|$serverFingerprint")

    fun constantTimeEquals(a: String, b: String): Boolean =
        java.security.MessageDigest.isEqual(a.toByteArray(), b.toByteArray())
}

/** A device on the network running LocalFiles. */
data class PeerInfo(
    val id: String,
    val name: String,
    val platform: String,
    val host: String,
    val port: Int,
    val fingerprint: String = "",
    val manual: Boolean = false,
    val features: List<String> = Protocol.FEATURES,
) {
    val address: String get() = if (host.contains(':')) "[$host]:$port" else "$host:$port"
    val platformLabel: String get() = when (platform) {
        "macos" -> "Mac"; "windows" -> "Windows"; "ios" -> "iPhone / iPad"; "android" -> "Android"; "linux" -> "Linux"
        else -> "Device"
    }
}

/** One file or folder on a remote device. [path] is relative to the shared folder, '/'-separated. */
data class RemoteEntry(val name: String, val path: String, val dir: Boolean, val size: Long, val mtime: Long?) {
    val hidden: Boolean get() = name.startsWith(".")
    val parentPath: String get() = path.substringBeforeLast('/', "")
    val ext: String get() = if (dir) "" else name.substringAfterLast('.', "").lowercase(Locale.ROOT)

    fun toJson(): Map<String, Any?> = mapOf("name" to name, "path" to path, "dir" to dir, "size" to size, "mtime" to mtime)

    companion object {
        fun from(m: Map<String, Any?>) = RemoteEntry(m.str("name"), m.str("path"), m.bool("dir"), m.long("size"), m.longOrNull("mtime"))
    }
}

data class RemoteRoot(val id: String, val name: String, val readOnly: Boolean)

object Format {
    fun bytes(b: Long): String {
        if (b < 1024) return "$b B"
        val u = arrayOf("KB", "MB", "GB", "TB")
        var v = b / 1024.0; var i = 0
        while (v >= 1024 && i < u.size - 1) { v /= 1024; i++ }
        return if (v < 10) String.format(Locale.US, "%.1f %s", v, u[i]) else String.format(Locale.US, "%.0f %s", v, u[i])
    }

    fun joinRel(a: String, b: String) = if (a.isEmpty()) b else if (b.isEmpty()) a else "$a/$b"

    /** "a.txt", then "a (1).txt", "a (2).txt", ... for which [exists] is false. */
    fun freeName(name: String, exists: (String) -> Boolean): String {
        if (!exists(name)) return name
        val dot = name.lastIndexOf('.')
        val (stem, ext) = if (dot > 0) name.substring(0, dot) to name.substring(dot) else name to ""
        var i = 1
        while (true) { val c = "$stem ($i)$ext"; if (!exists(c)) return c; i++ }
    }
}
