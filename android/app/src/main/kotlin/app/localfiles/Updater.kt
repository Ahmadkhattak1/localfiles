package app.localfiles

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.FileProvider
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

/**
 * Quiet updates from GitHub Releases. Checks once a little after the app opens (at most every few hours),
 * never shows a dialog and says nothing when offline. When a newer version exists, the Devices screen shows
 * a small "Update" banner. Tapping it downloads the APK and hands it to Android's installer.
 */
object Updater {
    const val REPO = "Ahmadkhattak1/localfiles"
    enum class Phase { Idle, Available, Downloading, Ready, Failed, NeedsReinstall }

    var phase by mutableStateOf(Phase.Idle); private set
    var latest by mutableStateOf<String?>(null); private set
    var progress by mutableFloatStateOf(0f); private set
    var releasePage = "https://github.com/$REPO/releases/latest"; private set

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var lastCheck = 0L
    private var apkUrl: String? = null
    private var apkSize = 0L
    private var apkDigest: String? = null

    fun current(ctx: Context): String =
        runCatching { ctx.packageManager.getPackageInfo(ctx.packageName, 0).versionName }.getOrNull() ?: "0.0.0"

    /** Called when the app comes to the front; checks at most every 6 hours. */
    fun checkSoon(ctx: Context) {
        val now = System.currentTimeMillis()
        if (now - lastCheck < 6 * 3600_000L || phase != Phase.Idle) return
        lastCheck = now
        val app = ctx.applicationContext
        scope.launch {
            delay(15_000)
            runCatching { withContext(Dispatchers.IO) { fetchLatest(app) } }
        }
    }

    private fun fetchLatest(ctx: Context) {
        val c = URL("https://api.github.com/repos/$REPO/releases/latest").openConnection() as HttpURLConnection
        c.connectTimeout = 15_000; c.readTimeout = 15_000
        c.setRequestProperty("Accept", "application/vnd.github+json")
        c.setRequestProperty("User-Agent", "LocalFiles/${current(ctx)}")
        try {
            if (c.responseCode != 200) return
            val json = JSONObject(c.inputStream.bufferedReader().readText())
            val tag = json.getString("tag_name")
            if (!isNewer(tag, current(ctx))) return
            releasePage = json.optString("html_url", releasePage)
            val assets = json.optJSONArray("assets")
            for (i in 0 until (assets?.length() ?: 0)) {
                val a = assets!!.getJSONObject(i)
                if (!a.getString("name").endsWith("-Android.apk")) continue
                apkUrl = a.getString("browser_download_url")
                apkSize = a.optLong("size")
                apkDigest = a.optString("digest").takeIf { it.startsWith("sha256:") }
            }
            if (apkUrl == null) return
            scope.launch { latest = clean(tag); phase = Phase.Available }
        } finally { c.disconnect() }
    }

    /** The banner's action. */
    fun updateNow(ctx: Context) {
        when (phase) {
            Phase.Downloading -> return
            Phase.Failed, Phase.NeedsReinstall -> { open(ctx, releasePage); return }
            Phase.Ready -> { install(ctx); return }
            else -> {}
        }
        val app = ctx.applicationContext
        phase = Phase.Downloading
        progress = 0f
        scope.launch {
            val apk = runCatching { withContext(Dispatchers.IO) { download(app) } }.getOrNull()
            phase = when {
                apk == null -> Phase.Failed
                !sameSigner(app, apk) -> Phase.NeedsReinstall
                else -> Phase.Ready
            }
            if (phase == Phase.Ready) install(app)
        }
    }

    private fun apkFile(ctx: Context) = File(File(ctx.cacheDir, "updates").apply { mkdirs() }, "LocalFiles.apk")

    private fun download(ctx: Context): File {
        val file = apkFile(ctx)
        val c = URL(apkUrl).openConnection() as HttpURLConnection
        c.connectTimeout = 15_000; c.readTimeout = 30_000
        c.setRequestProperty("User-Agent", "LocalFiles/${current(ctx)}")
        val md = MessageDigest.getInstance("SHA-256")
        try {
            check(c.responseCode == 200) { "HTTP ${c.responseCode}" }
            var done = 0L
            c.inputStream.use { input ->
                file.outputStream().use { out ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf); if (n < 0) break
                        out.write(buf, 0, n); md.update(buf, 0, n); done += n
                        if (apkSize > 0) { val p = done.toFloat() / apkSize; scope.launch { progress = p } }
                    }
                }
            }
            check(apkSize <= 0 || done == apkSize) { "Incomplete download" }
            apkDigest?.let { d ->
                val hex = md.digest().joinToString("") { "%02x".format(it) }
                check(hex.equals(d.removePrefix("sha256:"), ignoreCase = true)) { "Checksum mismatch" }
            }
            return file
        } finally { c.disconnect() }
    }

    /** Android refuses an update signed with a different key; spot that before sending the user to the installer. */
    private fun sameSigner(ctx: Context, apk: File): Boolean {
        val pm = ctx.packageManager
        val flags = PackageManager.GET_SIGNING_CERTIFICATES
        val mine = runCatching { pm.getPackageInfo(ctx.packageName, flags).signingInfo?.apkContentsSigners }.getOrNull()
        val theirs = runCatching { pm.getPackageArchiveInfo(apk.path, flags)?.signingInfo?.apkContentsSigners }.getOrNull()
        if (mine == null || theirs == null) return true // can't tell; let the installer decide
        return mine.map { it.toCharsString() }.toSet() == theirs.map { it.toCharsString() }.toSet()
    }

    private fun install(ctx: Context) {
        val uri = FileProvider.getUriForFile(ctx, "${ctx.packageName}.updates", apkFile(ctx))
        val i = Intent(Intent.ACTION_VIEW).setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        runCatching { ctx.startActivity(i) }.onFailure { phase = Phase.Failed }
    }

    private fun open(ctx: Context, url: String) {
        runCatching { ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
    }

    fun clean(tag: String) = tag.trim().removePrefix("v").removePrefix("V").takeWhile { it != '-' && it != '+' }

    fun isNewer(tag: String, current: String): Boolean {
        fun parts(v: String) = clean(v).split('.').map { it.toIntOrNull() ?: 0 }.let { it + List(maxOf(0, 3 - it.size)) { 0 } }
        for ((a, b) in parts(tag).zip(parts(current))) if (a != b) return a > b
        return false
    }
}
