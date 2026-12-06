package app.localfiles.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.widget.MediaController
import android.widget.VideoView
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.outlined.Download
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import app.localfiles.AndroidHost
import app.localfiles.Storage
import app.localfiles.core.RemoteEntry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

/** Previews a remote photo, video, audio file, PDF or text file before downloading it. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PreviewScreen(m: BrowserModel, e: RemoteEntry) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(e.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = { IconButton({ Nav.pop() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") } },
                actions = { IconButton({ m.download(listOf(e)); Nav.pop() }) { Icon(Icons.Outlined.Download, "Download") } },
            )
        },
    ) { pad ->
        Box(Modifier.padding(pad).fillMaxSize(), contentAlignment = Alignment.Center) {
            when {
                e.ext in AndroidHost.VIDEO || e.ext in AndroidHost.AUDIO -> VideoPreview(m, e)
                else -> FilePreview(m, e)
            }
        }
    }
}

@Composable
private fun VideoPreview(m: BrowserModel, e: RemoteEntry) {
    val root = m.root ?: return
    val url = remember(e.path) { m.st.relay.url(m.client, root.id, e.path, Storage.mime(e.name)) }
    DisposableEffect(url) { onDispose { m.st.relay.release(url) } }
    Box(Modifier.fillMaxSize().background(Color.Black), contentAlignment = Alignment.Center) {
        AndroidView(factory = { ctx ->
            VideoView(ctx).apply {
                val mc = MediaController(ctx)
                mc.setAnchorView(this)
                setMediaController(mc)
                setVideoURI(Uri.parse(url))
                setOnPreparedListener { start(); mc.show(3000) }
            }
        }, onRelease = { it.stopPlayback() })
    }
}

private sealed class Loaded {
    object Loading : Loaded()
    data class Failed(val message: String) : Loaded()
    data class Ok(val file: File) : Loaded()
}

@Composable
private fun FilePreview(m: BrowserModel, e: RemoteEntry) {
    val root = m.root ?: return
    val state by produceState<Loaded>(Loaded.Loading, e.path) {
        value = withContext(Dispatchers.IO) {
            val dir = File(m.st.app.cacheDir, "preview").apply { deleteRecursively(); mkdirs() }
            runCatching { Loaded.Ok(m.client.download(root.id, e.path, File(dir, e.name))) }
                .getOrElse { Loaded.Failed(it.message ?: "Couldn't load the preview") }
        }
    }
    when (val s = state) {
        Loaded.Loading -> CircularProgressIndicator()
        is Loaded.Failed -> EmptyState(Icons.Outlined.ErrorOutline, "Can't preview this file", s.message)
        is Loaded.Ok -> when {
            e.ext in AndroidHost.IMAGE -> ImagePreview(s.file)
            e.ext == "pdf" -> PdfPreview(s.file)
            else -> TextPreview(s.file)
        }
    }
}

@Composable
private fun ImagePreview(f: File) {
    val px = with(LocalDensity.current) { (LocalConfiguration.current.screenHeightDp.dp).roundToPx() * 2 }
    val bmp = remember(f) {
        val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(f.path, o)
        var sample = 1
        while (maxOf(o.outWidth, o.outHeight) / (sample * 2) >= px) sample *= 2
        BitmapFactory.decodeFile(f.path, BitmapFactory.Options().apply { inSampleSize = sample })
            ?: runCatching { android.media.ThumbnailUtils.createImageThumbnail(f, android.util.Size(px, px), null) }.getOrNull()
    }
    if (bmp == null) { EmptyState(Icons.Outlined.ErrorOutline, "Can't show this image", "Download it to open it in another app."); return }
    var scale by remember { mutableFloatStateOf(1f) }
    var ox by remember { mutableFloatStateOf(0f) }
    var oy by remember { mutableFloatStateOf(0f) }
    Image(bmp.asImageBitmap(), "Photo preview", Modifier.fillMaxSize()
        .pointerInput(Unit) {
            detectTransformGestures { _, pan, zoom, _ ->
                scale = (scale * zoom).coerceIn(1f, 8f)
                if (scale == 1f) { ox = 0f; oy = 0f } else { ox += pan.x; oy += pan.y }
            }
        }
        .graphicsLayer(scaleX = scale, scaleY = scale, translationX = ox, translationY = oy))
}

@Composable
private fun PdfPreview(f: File) {
    val widthPx = with(LocalDensity.current) { LocalConfiguration.current.screenWidthDp.dp.roundToPx() }
    val doc = remember(f) {
        runCatching { PdfRenderer(ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY)) }.getOrNull()
    }
    DisposableEffect(doc) { onDispose { runCatching { doc?.close() } } }
    if (doc == null) { EmptyState(Icons.Outlined.ErrorOutline, "Can't open this PDF", "It may be protected with a password."); return }
    val lock = remember { Any() }
    LazyColumn(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surfaceVariant),
        contentPadding = PaddingValues(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        items(doc.pageCount) { i ->
            val page by produceState<Bitmap?>(null, i) {
                value = withContext(Dispatchers.IO) {
                    synchronized(lock) {
                        runCatching {
                            doc.openPage(i).use { p ->
                                val w = widthPx
                                val h = (w.toFloat() * p.height / p.width).toInt().coerceAtLeast(1)
                                Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888).also {
                                    it.eraseColor(android.graphics.Color.WHITE)
                                    p.render(it, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                }
                            }
                        }.getOrNull()
                    }
                }
            }
            val b = page
            if (b != null) Image(b.asImageBitmap(), "Page ${i + 1}", Modifier.fillMaxWidth().aspectRatio(b.width.toFloat() / b.height))
            else Box(Modifier.fillMaxWidth().aspectRatio(0.707f).background(Color.White))
        }
    }
}

@Composable
private fun TextPreview(f: File) {
    val text = remember(f) { runCatching { f.readText().take(500_000) }.getOrDefault("") }
    SelectionContainer {
        Text(text, Modifier.fillMaxSize().verticalScroll(rememberScrollState()).horizontalScroll(rememberScrollState()).padding(16.dp),
            fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
    }
}
