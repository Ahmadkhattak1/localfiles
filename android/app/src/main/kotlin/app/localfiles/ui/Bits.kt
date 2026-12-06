package app.localfiles.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.North
import androidx.compose.material.icons.outlined.South
import androidx.compose.material.icons.outlined.SystemUpdate
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.localfiles.Transfer
import app.localfiles.Updater
import app.localfiles.core.Format

val Green = Color(0xFF15803D)
val GreenBg = Color(0x2216A34A)

private const val ENCRYPTION_TEXT =
    "Everything LocalFiles sends between your devices is encrypted (TLS).\n\n" +
        "Each device has its own certificate. Once you trust a device, LocalFiles remembers its certificate and refuses " +
        "to connect if it ever changes, so nobody can pretend to be it.\n\n" +
        "Your PIN never crosses the network: devices prove they know it with a one-time challenge."

/** A green "Encrypted" pill; tapping it explains how connections are protected. */
@Composable
fun EncryptedPill(label: String = "Encrypted", modifier: Modifier = Modifier) {
    var open by remember { mutableStateOf(false) }
    Surface(shape = RoundedCornerShape(50), color = GreenBg, modifier = modifier.clickable { open = true }) {
        Row(Modifier.padding(horizontal = 10.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Outlined.Lock, null, Modifier.size(14.dp), tint = Green)
            Spacer(Modifier.width(4.dp))
            Text(label, style = MaterialTheme.typography.labelMedium, color = Green)
        }
    }
    if (open) InfoDialog("Encrypted connections", ENCRYPTION_TEXT) { open = false }
}

@Composable
fun InfoDialog(title: String, body: String, onDismiss: () -> Unit) {
    AlertDialog(onDismissRequest = onDismiss, title = { Text(title) }, text = { Text(body) },
        confirmButton = { TextButton(onDismiss) { Text("OK") } })
}

/** A small (i) button that explains a setting. */
@Composable
fun InfoButton(title: String, body: String) {
    var open by remember { mutableStateOf(false) }
    IconButton({ open = true }, Modifier.size(32.dp)) {
        Icon(Icons.Outlined.Info, "About $title", Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
    if (open) InfoDialog(title, body) { open = false }
}

/**
 * The slim bar at the top of the device browser for the transfers just started there: what, where to,
 * how far, and a way to the Transfers tab.
 */
@Composable
fun TransferBar(items: List<Transfer>, onOpenTransfers: () -> Unit, onClose: () -> Unit) {
    if (items.isEmpty()) return
    val upload = items.first().upload
    val total = items.sumOf { maxOf(0L, it.total) }
    val done = items.sumOf { if (it.state == Transfer.State.Done) maxOf(it.total, it.done) else it.done }
    val finished = items.all { it.finished }
    val failed = items.count { it.state == Transfer.State.Failed }
    val pct = if (total > 0) (done * 100 / total).toInt().coerceIn(0, 100) else 0
    val what = if (items.size == 1) items[0].name else "${items.size} files"
    val title = when {
        finished && failed > 0 -> "$failed of ${items.size} failed"
        finished -> (if (upload) "Sent " else "Downloaded ") + what
        else -> (if (upload) "Sending " else "Downloading ") + what + " · $pct%"
    }
    val where = if (upload) "To ${items[0].where}" else "From ${items[0].peerName} to your Downloads folder"
    Surface(color = MaterialTheme.colorScheme.surfaceContainerHigh, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.padding(start = 16.dp, end = 4.dp, top = 8.dp, bottom = 8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                val (icon, tint) = when {
                    finished && failed > 0 -> Icons.Outlined.ErrorOutline to MaterialTheme.colorScheme.error
                    finished -> Icons.Outlined.CheckCircle to Green
                    else -> (if (upload) Icons.Outlined.North else Icons.Outlined.South) to MaterialTheme.colorScheme.primary
                }
                Icon(icon, null, Modifier.size(22.dp), tint = tint)
                Spacer(Modifier.width(12.dp))
                Column(Modifier.weight(1f)) {
                    Text(title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text("$where · ${Format.bytes(done)} of ${Format.bytes(total)}", style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                TextButton(onOpenTransfers) { Text("View in Transfers") }
                IconButton(onClose) { Icon(Icons.Outlined.Close, "Close") }
            }
            if (!finished) {
                Spacer(Modifier.height(6.dp))
                LinearProgressIndicator({ pct / 100f }, Modifier.fillMaxWidth().padding(end = 12.dp))
            }
        }
    }
}

@Composable
fun SectionHeader(title: String, info: Pair<String, String>? = null, trailing: (@Composable () -> Unit)? = null) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.Start) {
        Text(title, style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
        if (info != null) InfoButton(info.first, info.second)
        Spacer(Modifier.weight(1f))
        trailing?.invoke()
    }
}

/** Shown only when a newer release exists. Never a popup. */
@Composable
fun UpdateBanner() {
    val u = Updater
    val ctx = LocalContext.current
    val v = u.latest ?: return
    if (u.phase == Updater.Phase.Idle) return
    val (title, sub) = when (u.phase) {
        Updater.Phase.Downloading -> "Downloading $v…" to "${(u.progress * 100).toInt()}%"
        Updater.Phase.Ready -> "Install $v" to "Tap to open the installer"
        Updater.Phase.Failed -> "Update didn't finish" to "Tap to get it from GitHub instead"
        Updater.Phase.NeedsReinstall -> "Version $v needs a fresh install" to "It's signed differently. Uninstall this one, then install it from GitHub."
        else -> "Update to $v" to "Tap to download and install"
    }
    Surface(color = MaterialTheme.colorScheme.secondaryContainer, modifier = Modifier.fillMaxWidth().clickable { u.updateNow(ctx) }) {
        Column(Modifier.padding(horizontal = 16.dp, vertical = 10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.SystemUpdate, null, Modifier.size(18.dp))
                Spacer(Modifier.width(10.dp))
                Text(title, style = MaterialTheme.typography.titleSmall)
            }
            Text(sub, Modifier.padding(start = 28.dp), style = MaterialTheme.typography.bodySmall)
            if (u.phase == Updater.Phase.Downloading)
                LinearProgressIndicator({ u.progress }, Modifier.fillMaxWidth().padding(top = 6.dp))
        }
    }
}
