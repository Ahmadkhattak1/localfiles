package app.localfiles.ui

import android.graphics.BitmapFactory
import android.text.format.DateUtils
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.outlined.Android
import androidx.compose.material.icons.outlined.Computer
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.DesktopWindows
import androidx.compose.material.icons.outlined.FolderZip
import androidx.compose.material.icons.outlined.Image
import androidx.compose.material.icons.outlined.InsertDriveFile
import androidx.compose.material.icons.outlined.LaptopMac
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material.icons.outlined.MusicNote
import androidx.compose.material.icons.outlined.PhoneAndroid
import androidx.compose.material.icons.outlined.PhoneIphone
import androidx.compose.material.icons.outlined.PictureAsPdf
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import app.localfiles.AndroidHost
import app.localfiles.core.PeerClient
import app.localfiles.core.RemoteEntry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

fun platformIcon(platform: String): ImageVector = when (platform) {
    "macos" -> Icons.Outlined.LaptopMac
    "windows" -> Icons.Outlined.DesktopWindows
    "ios" -> Icons.Outlined.PhoneIphone
    "android" -> Icons.Outlined.PhoneAndroid
    else -> Icons.Outlined.Computer
}

@Suppress("DEPRECATION")
fun fileIcon(e: RemoteEntry): ImageVector = when {
    e.dir -> Icons.Filled.Folder
    e.ext in AndroidHost.IMAGE -> Icons.Outlined.Image
    e.ext in AndroidHost.VIDEO -> Icons.Outlined.Movie
    e.ext in AndroidHost.AUDIO -> Icons.Outlined.MusicNote
    e.ext == "pdf" -> Icons.Outlined.PictureAsPdf
    e.ext in setOf("zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz") -> Icons.Outlined.FolderZip
    e.ext == "apk" -> Icons.Outlined.Android
    e.ext in AndroidHost.TEXT || e.ext in setOf("doc", "docx", "pages", "rtf", "odt") -> Icons.Outlined.Description
    else -> Icons.Outlined.InsertDriveFile
}

fun iconTint(e: RemoteEntry): Color = when {
    e.dir -> Color(0xFF3B82F6)
    e.ext in AndroidHost.IMAGE -> Color(0xFF10B981)
    e.ext in AndroidHost.VIDEO -> Color(0xFFEF4444)
    e.ext in AndroidHost.AUDIO -> Color(0xFFF59E0B)
    e.ext == "pdf" -> Color(0xFFDC2626)
    else -> Color(0xFF64748B)
}

fun canThumb(e: RemoteEntry) = !e.dir && (e.ext in AndroidHost.IMAGE || e.ext in AndroidHost.VIDEO || e.ext == "pdf")

fun dateText(ms: Long?): String {
    if (ms == null || ms <= 0) return ""
    return DateUtils.getRelativeTimeSpanString(ms, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS, DateUtils.FORMAT_ABBREV_RELATIVE).toString()
}

/** Thumbnails from other devices, cached by root|path|size|mtime and fetched 4 at a time. */
object Thumbs {
    private val cache = LruCache<String, ImageBitmap>(300)
    private val missing = HashSet<String>()
    private val gate = Semaphore(4)

    suspend fun load(client: PeerClient, root: String, e: RemoteEntry, px: Int): ImageBitmap? {
        val key = "${client.peer.id}|$root|${e.path}|${e.size}-${e.mtime}|$px"
        cache.get(key)?.let { return it }
        if (synchronized(missing) { key in missing }) return null
        return gate.withPermit {
            withContext(Dispatchers.IO) {
                val bytes = runCatching { client.thumb(root, e.path, px) }.getOrNull()
                val bmp = bytes?.let { BitmapFactory.decodeByteArray(it, 0, it.size) }?.asImageBitmap()
                if (bmp != null) cache.put(key, bmp) else synchronized(missing) { missing += key }
                bmp
            }
        }
    }
}

@Composable
fun EntryIcon(e: RemoteEntry, client: PeerClient?, root: String?, thumbs: Boolean, size: Int = 44) {
    val bmp by produceState<ImageBitmap?>(null, e.path, e.mtime, thumbs) {
        value = if (thumbs && client != null && root != null && canThumb(e)) Thumbs.load(client, root, e, 160) else null
    }
    Box(
        Modifier.size(size.dp).clip(RoundedCornerShape(10.dp)).background(iconTint(e).copy(alpha = 0.12f)),
        contentAlignment = Alignment.Center,
    ) {
        val b = bmp
        if (b != null) Image(b, null, Modifier.size(size.dp), contentScale = ContentScale.Crop)
        else Icon(fileIcon(e), null, tint = iconTint(e), modifier = Modifier.size((size * 0.58f).dp))
    }
}

@Composable
fun TextInputDialog(title: String, label: String, initial: String = "", confirm: String = "OK", onDismiss: () -> Unit, onConfirm: (String) -> Unit) {
    var text by remember { mutableStateOf(initial) }
    val focus = remember { FocusRequester() }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            OutlinedTextField(text, { text = it }, label = { Text(label) }, singleLine = true,
                keyboardActions = KeyboardActions(onDone = { if (text.isNotBlank()) onConfirm(text.trim()) }),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                modifier = Modifier.fillMaxWidth().focusRequester(focus))
        },
        confirmButton = { TextButton({ onConfirm(text.trim()) }, enabled = text.isNotBlank()) { Text(confirm) } },
        dismissButton = { TextButton(onDismiss) { Text("Cancel") } },
    )
    LaunchedEffect(Unit) { kotlinx.coroutines.delay(150); runCatching { focus.requestFocus() } }
}

@Composable
fun PinDialog(deviceName: String, busy: Boolean, error: String?, onDismiss: () -> Unit, onConnect: (pin: String, remember: Boolean) -> Unit) {
    var pin by remember { mutableStateOf("") }
    var rememberMe by remember { mutableStateOf(true) }
    val focus = remember { FocusRequester() }
    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text("Connect to $deviceName") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Enter the PIN shown on $deviceName under Share this device.", style = MaterialTheme.typography.bodyMedium)
                OutlinedTextField(pin, { pin = it.take(32) }, label = { Text("PIN") }, singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword, imeAction = ImeAction.Go),
                    keyboardActions = KeyboardActions(onGo = { if (pin.isNotEmpty() && !busy) onConnect(pin, rememberMe) }),
                    isError = error != null,
                    modifier = Modifier.fillMaxWidth().focusRequester(focus))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Checkbox(rememberMe, { rememberMe = it })
                    Text("Trust this device (no PIN next time)", style = MaterialTheme.typography.bodyMedium)
                }
                if (error != null) Text(error, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                if (busy) Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp); Spacer(Modifier.size(8.dp)); Text("Connecting…")
                }
            }
        },
        confirmButton = { TextButton({ onConnect(pin, rememberMe) }, enabled = pin.isNotEmpty() && !busy) { Text("Connect") } },
        dismissButton = { TextButton(onDismiss, enabled = !busy) { Text("Cancel") } },
    )
    LaunchedEffect(Unit) { kotlinx.coroutines.delay(150); runCatching { focus.requestFocus() } }
}

@Composable
fun EmptyState(icon: ImageVector, title: String, body: String, modifier: Modifier = Modifier, action: (@Composable () -> Unit)? = null) {
    Column(modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Icon(icon, null, Modifier.size(56.dp), tint = MaterialTheme.colorScheme.outline)
        Spacer(Modifier.height(12.dp))
        Text(title, style = MaterialTheme.typography.titleMedium)
        Spacer(Modifier.height(6.dp))
        Text(body, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (action != null) { Spacer(Modifier.height(16.dp)); action() }
    }
}
