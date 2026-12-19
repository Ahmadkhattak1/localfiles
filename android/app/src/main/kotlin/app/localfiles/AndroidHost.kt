package app.localfiles

import android.content.ClipData
import android.content.ClipboardManager
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.ThumbnailUtils
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.util.Size
import app.localfiles.core.ServerHost
import app.localfiles.core.TrustedDevice
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Android side of the file server: thumbnails, clipboard, deleting, and keeping state. */
class AndroidHost(private val state: AppState) : ServerHost {
    private val main = Handler(Looper.getMainLooper())

    companion object {
        val IMAGE = setOf("jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "dng")
        val VIDEO = setOf("mp4", "m4v", "mov", "3gp", "mkv", "webm", "avi")
        val AUDIO = setOf("mp3", "m4a", "aac", "flac", "wav", "ogg", "opus")
        val TEXT = setOf("txt", "md", "log", "json", "csv", "xml", "yml", "yaml", "ini", "conf", "kt", "java", "swift", "cs",
            "py", "js", "ts", "html", "css", "sh", "c", "h", "cpp", "go", "rs", "sql", "toml", "gradle", "kts")
    }

    override fun thumbnail(file: File, size: Int): ByteArray? {
        val ext = file.extension.lowercase()
        val bmp: Bitmap = when (ext) {
            in IMAGE -> ThumbnailUtils.createImageThumbnail(file, Size(size, size), null)
            in VIDEO -> ThumbnailUtils.createVideoThumbnail(file, Size(size, size), null)
            "pdf" -> pdfPage(file, size)
            else -> return null
        }
        val scaled = fit(bmp, size)
        return ByteArrayOutputStream().use { out ->
            scaled.compress(Bitmap.CompressFormat.JPEG, 82, out)
            out.toByteArray()
        }
    }

    private fun fit(b: Bitmap, size: Int): Bitmap {
        val m = maxOf(b.width, b.height)
        if (m <= size) return b
        val s = size.toFloat() / m
        return Bitmap.createScaledBitmap(b, maxOf(1, (b.width * s).toInt()), maxOf(1, (b.height * s).toInt()), true)
    }

    private fun pdfPage(file: File, size: Int): Bitmap =
        ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY).use { fd ->
            PdfRenderer(fd).use { r ->
                r.openPage(0).use { page ->
                    val s = size.toFloat() / maxOf(page.width, page.height)
                    val bmp = Bitmap.createBitmap(maxOf(1, (page.width * s).toInt()), maxOf(1, (page.height * s).toInt()), Bitmap.Config.ARGB_8888)
                    bmp.eraseColor(Color.WHITE)
                    page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    bmp
                }
            }
        }

    private fun <T> onMain(block: () -> T): T? {
        if (Looper.myLooper() == Looper.getMainLooper()) return block()
        var result: T? = null
        val latch = CountDownLatch(1)
        main.post { try { result = block() } catch (_: Exception) {} finally { latch.countDown() } }
        latch.await(3, TimeUnit.SECONDS)
        return result
    }

    // Android only lets the app in front read the clipboard, like iOS.
    override fun readClipboard(): String? {
        if (!state.inForeground) return null
        return onMain {
            val cm = state.app.getSystemService(ClipboardManager::class.java)
            val clip = cm.primaryClip
            if (clip == null || clip.itemCount == 0) "" else clip.getItemAt(0).coerceToText(state.app)?.toString() ?: ""
        }
    }

    override fun writeClipboard(text: String): Boolean = onMain {
        state.lastReceivedClip = text
        state.app.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("LocalFiles", text))
        true
    } ?: false

    override fun trash(file: File): Boolean {
        val ok = file.deleteRecursively()
        if (ok) runCatching { android.media.MediaScannerConnection.scanFile(state.app, arrayOf(file.path), null, null) }
        return ok
    }

    override fun trustedDevicesChanged(devices: List<TrustedDevice>) {
        state.settings.trustedDevices = devices
        main.post { state.trustedVersion++ }
    }

    override fun activity(message: String) {
        main.post { state.log(message) }
    }

    override fun received(clientName: String, file: File) {
        val where = state.sharedRoots().firstOrNull { file.absolutePath.startsWith(it.dir.absolutePath) }
            ?.let { r -> (r.name + file.parentFile!!.absolutePath.removePrefix(r.dir.absolutePath)) }
            ?: file.parent.orEmpty()
        val size = file.length()
        main.post {
            state.transfers.addReceived(file.name, clientName, where, size)
            LocalFilesService.received(state.app, clientName, file.name, where)
            if (state.settings.saveToGallery && Storage.isMedia(file.name)) state.saveToGallery(listOf(file), quiet = true)
            if (file.parentFile?.absolutePath == state.sharedDir.absolutePath) { state.recentlyAdded += file.path; state.sharedVersion++ }
        }
    }
}
