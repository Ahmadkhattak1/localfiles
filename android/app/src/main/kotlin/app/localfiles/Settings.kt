package app.localfiles

import android.content.Context
import android.os.Build
import app.localfiles.core.Json
import app.localfiles.core.TrustedDevice
import app.localfiles.core.bool
import app.localfiles.core.long
import app.localfiles.core.objs
import app.localfiles.core.str
import java.security.SecureRandom

data class RootSetting(val id: String, val name: String, val path: String, val readOnly: Boolean) {
    fun toJson() = mapOf("id" to id, "name" to name, "path" to path, "readOnly" to readOnly)
}

/** What we keep for a device that trusts us: its pinned certificate fingerprint and our device key. */
data class PeerKey(val fingerprint: String, val deviceKey: String)

data class SyncPair(
    val id: String, val peerId: String, val peerName: String, val root: String, val rootName: String,
    val remotePath: String, val localPath: String, val lastRun: Long = 0, val lastResult: String = "",
) {
    fun toJson() = mapOf("id" to id, "peerId" to peerId, "peerName" to peerName, "root" to root, "rootName" to rootName,
        "remotePath" to remotePath, "localPath" to localPath, "lastRun" to lastRun, "lastResult" to lastResult)
    val remoteLabel get() = "$peerName › $rootName" + if (remotePath.isEmpty()) "" else " › ${remotePath.replace("/", " › ")}"
}

/** Small settings store on SharedPreferences, with JSON for the lists. */
class Settings(ctx: Context) {
    private val p = ctx.getSharedPreferences("localfiles", Context.MODE_PRIVATE)

    private fun json(key: String): Map<String, Any?> = runCatching { Json.obj(p.getString(key, null) ?: "{}") }.getOrDefault(emptyMap())

    var deviceName: String
        get() = p.getString("deviceName", null) ?: defaultName(ctxName)
        set(v) = p.edit().putString("deviceName", v.trim().ifEmpty { defaultName(ctxName) }).apply()
    private val ctxName = runCatching { android.provider.Settings.Global.getString(ctx.contentResolver, "device_name") }.getOrNull()
    private fun defaultName(n: String?) = n?.takeIf { it.isNotBlank() } ?: "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"

    var pin: String
        get() = p.getString("pin", null) ?: newPin().also { pin = it }
        set(v) = p.edit().putString("pin", v).apply()

    fun newPin() = (SecureRandom().nextInt(900_000) + 100_000).toString()

    var sharing: Boolean
        get() = p.getBoolean("sharing", false)
        set(v) = p.edit().putBoolean("sharing", v).apply()

    /** Also put photos and videos other devices send here into the Gallery. */
    var saveToGallery: Boolean
        get() = p.getBoolean("saveToGallery", true)
        set(v) = p.edit().putBoolean("saveToGallery", v).apply()

    var clipboardShare: Boolean
        get() = p.getBoolean("clipboard", false)
        set(v) = p.edit().putBoolean("clipboard", v).apply()

    /** Shared folders; null means "not chosen yet" (the whole internal storage is shared by default). */
    var roots: List<RootSetting>?
        get() = if (!p.contains("roots")) null else json("roots").objs("list").map {
            RootSetting(it.str("id"), it.str("name"), it.str("path"), it.bool("readOnly"))
        }
        set(v) = p.edit().apply { if (v == null) remove("roots") else putString("roots", Json.write(mapOf("list" to v.map { it.toJson() }))) }.apply()

    var trustedDevices: List<TrustedDevice>
        get() = json("trusted").objs("list").map(TrustedDevice::from)
        set(v) = p.edit().putString("trusted", Json.write(mapOf("list" to v.map { it.toJson() }))).apply()

    fun peerKey(id: String): PeerKey? = json("peerKeys")[id]?.let {
        @Suppress("UNCHECKED_CAST") val m = it as Map<String, Any?>
        PeerKey(m.str("fp"), m.str("key"))
    }

    @Synchronized
    fun setPeerKey(id: String, key: PeerKey?) {
        val all = json("peerKeys").toMutableMap()
        if (key == null) all.remove(id) else all[id] = mapOf("fp" to key.fingerprint, "key" to key.deviceKey)
        p.edit().putString("peerKeys", Json.write(all)).apply()
    }

    var manualPeers: List<String>
        get() = (json("manual")["list"] as? List<*>)?.filterIsInstance<String>() ?: emptyList()
        set(v) = p.edit().putString("manual", Json.write(mapOf("list" to v.distinct()))).apply()

    var syncPairs: List<SyncPair>
        get() = json("sync").objs("list").map {
            SyncPair(it.str("id"), it.str("peerId"), it.str("peerName"), it.str("root"), it.str("rootName"),
                it.str("remotePath"), it.str("localPath"), it.long("lastRun"), it.str("lastResult"))
        }
        set(v) = p.edit().putString("sync", Json.write(mapOf("list" to v.map { it.toJson() }))).apply()

    var sortMode: Int
        get() = p.getInt("sort", 0)
        set(v) = p.edit().putInt("sort", v).apply()

    var showHidden: Boolean
        get() = p.getBoolean("hidden", false)
        set(v) = p.edit().putBoolean("hidden", v).apply()
}
