package app.localfiles

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings as AndroidSettings
import android.webkit.MimeTypeMap
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Storage access, download destinations and content-URI helpers. */
object Storage {
    /** True when the app may read and write all of shared storage (needed to share it). */
    fun hasAllFiles(ctx: Context): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) Environment.isExternalStorageManager()
        else ctx.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED

    /** The settings screen where the user grants "All files access" (Android 11+). */
    fun allFilesIntent(ctx: Context): Intent? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R)
            Intent(AndroidSettings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:${ctx.packageName}"))
        else null

    val internal: File get() = Environment.getExternalStorageDirectory()

    /** Internal storage plus any SD cards / USB drives, as shareable roots. */
    fun volumes(ctx: Context): List<RootSetting> {
        val out = mutableListOf(RootSetting("internal", "Internal storage", internal.path, false))
        val sm = ctx.getSystemService(StorageManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            for (v in sm.storageVolumes) {
                val dir = v.directory ?: continue
                if (v.isPrimary || !dir.canRead()) continue
                out += RootSetting("vol-" + (v.uuid ?: dir.name), v.getDescription(ctx), dir.path, false)
            }
        }
        return out
    }

    /** Maps a folder picked with ACTION_OPEN_DOCUMENT_TREE to a file path, for local storage. */
    fun treeToPath(uri: Uri): String? {
        if (uri.authority != "com.android.externalstorage.documents") return null
        val docId = runCatching { DocumentsContract.getTreeDocumentId(uri) }.getOrNull() ?: return null
        val vol = docId.substringBefore(':')
        val rel = docId.substringAfter(':', "")
        val base = if (vol == "primary") internal.path else "/storage/$vol"
        return if (rel.isEmpty()) base else "$base/$rel"
    }

    fun downloadsDir(): File = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), "LocalFiles")

    fun mime(name: String): String =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"

    /** Picks "name", "name (1)", ... that doesn't exist in [dir]. */
    fun free(dir: File, name: String): File = File(dir, app.localfiles.core.Format.freeName(name) { File(dir, it).exists() || File(dir, "$it.lfpart").exists() })

    /** Gets a content:// URI for a file we wrote to shared storage, so other apps can open it. */
    fun scan(ctx: Context, f: File): Uri? {
        val latch = CountDownLatch(1)
        var result: Uri? = null
        MediaScannerConnection.scanFile(ctx, arrayOf(f.path), arrayOf(mime(f.name))) { _, uri -> result = uri; latch.countDown() }
        latch.await(10, TimeUnit.SECONDS)
        return result
    }

    /** True for photos and videos the Gallery can show. */
    fun isMedia(name: String): Boolean = mime(name).let { it.startsWith("image/") || it.startsWith("video/") }

    /** Copies a photo or video into Pictures/LocalFiles or Movies/LocalFiles, so the Gallery and other apps see it. */
    fun publishToGallery(ctx: Context, file: File): Uri {
        val cr = ctx.contentResolver
        val type = mime(file.name)
        val video = type.startsWith("video/")
        val collection = if (video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.MIME_TYPE, type)
            put(MediaStore.MediaColumns.RELATIVE_PATH, (if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES) + "/LocalFiles")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = cr.insert(collection, values) ?: throw IOException("Could not save to the Gallery")
        try {
            cr.openOutputStream(uri)!!.use { out -> file.inputStream().use { it.copyTo(out, 256 * 1024) } }
            cr.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            cr.delete(uri, null, null); throw e
        }
        return uri
    }

    /** Copies a finished file into Downloads/LocalFiles/[subdir] through MediaStore (no storage permission needed). */
    fun publishToDownloads(ctx: Context, temp: File, subdir: String, name: String): Uri {
        val cr = ctx.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, mime(name))
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/LocalFiles" + if (subdir.isEmpty()) "" else "/$subdir")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = cr.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: throw IOException("Could not save to Downloads")
        try {
            cr.openOutputStream(uri)!!.use { out -> temp.inputStream().use { it.copyTo(out, 128 * 1024) } }
            cr.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            cr.delete(uri, null, null); throw e
        }
        return uri
    }

    data class UriInfo(val name: String, val size: Long?)

    fun info(ctx: Context, uri: Uri): UriInfo {
        var name: String? = null
        var size: Long? = null
        runCatching {
            ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val ni = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val si = c.getColumnIndex(OpenableColumns.SIZE)
                    if (ni >= 0 && !c.isNull(ni)) name = c.getString(ni)
                    if (si >= 0 && !c.isNull(si)) size = c.getLong(si)
                }
            }
        }
        if (uri.scheme == "file") uri.path?.let { File(it) }?.let { name = it.name; size = it.length() }
        return UriInfo(name ?: uri.lastPathSegment?.substringAfterLast('/') ?: "file", size)
    }

    /** Opens [uri] positioned at [offset]. */
    fun openAt(ctx: Context, uri: Uri, offset: Long): InputStream {
        val s = ctx.contentResolver.openInputStream(uri) ?: throw IOException("Can't read the file")
        skipFully(s, offset)
        return s
    }

    fun skipFully(s: InputStream, n: Long) {
        var left = n
        while (left > 0) {
            val k = s.skip(left)
            if (k <= 0) { if (s.read() < 0) throw IOException("File is shorter than expected"); left-- } else left -= k
        }
    }

    data class TreeItem(val uri: Uri, val relDir: String, val name: String, val size: Long, val isDir: Boolean)

    /** Lists every file and folder under a picked folder (ACTION_OPEN_DOCUMENT_TREE). */
    fun walkTree(ctx: Context, tree: Uri): Pair<String, List<TreeItem>> {
        val cr = ctx.contentResolver
        val rootId = DocumentsContract.getTreeDocumentId(tree)
        var rootName = "Folder"
        cr.query(DocumentsContract.buildDocumentUriUsingTree(tree, rootId), arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) rootName = it.getString(0)
        }
        val out = mutableListOf<TreeItem>()
        fun walk(docId: String, rel: String) {
            val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, docId)
            cr.query(children, arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE, DocumentsContract.Document.COLUMN_SIZE), null, null, null)?.use { c ->
                while (c.moveToNext()) {
                    val id = c.getString(0); val name = c.getString(1); val isDir = c.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR
                    val size = if (c.isNull(3)) 0L else c.getLong(3)
                    out += TreeItem(DocumentsContract.buildDocumentUriUsingTree(tree, id), rel, name, size, isDir)
                    if (isDir) walk(id, if (rel.isEmpty()) name else "$rel/$name")
                }
            }
        }
        walk(rootId, "")
        return rootName to out
    }
}
