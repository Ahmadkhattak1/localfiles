package app.localfiles.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.ClearAll
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.North
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.South
import androidx.compose.material.icons.outlined.SwapVert
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.localfiles.LocalFilesApp
import app.localfiles.Transfer
import app.localfiles.core.Format

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun TransfersScreen(modifier: Modifier) {
    val tr = LocalFilesApp.state.transfers
    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(title = { Text("Transfers") }, actions = {
                if (tr.list.any { it.finished }) IconButton({ tr.clearFinished() }) { Icon(Icons.Outlined.ClearAll, "Clear finished") }
            })
        },
    ) { pad ->
        if (tr.list.isEmpty()) {
            EmptyState(Icons.Outlined.SwapVert, "No transfers yet",
                "Files you download or send show up here, with their progress.", Modifier.padding(pad))
            return@Scaffold
        }
        LazyColumn(Modifier.padding(pad).fillMaxSize(), contentPadding = PaddingValues(vertical = 8.dp)) {
            items(tr.list, key = { it.id }) { t ->
                TransferRow(t, onOpen = { tr.open(t) }, onCancel = { tr.cancel(t) }, onRetry = { tr.retry(t) })
                HorizontalDivider(Modifier.padding(start = 56.dp))
            }
        }
    }
}

@Composable
private fun TransferRow(t: Transfer, onOpen: () -> Unit, onCancel: () -> Unit, onRetry: () -> Unit) {
    val clickable = t.state == Transfer.State.Done && t.result != null
    Row(
        Modifier.fillMaxWidth().then(if (clickable) Modifier.clickable(onClick = onOpen) else Modifier).padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        val (icon, tint) = when (t.state) {
            Transfer.State.Done -> Icons.Outlined.CheckCircle to MaterialTheme.colorScheme.primary
            Transfer.State.Failed -> Icons.Outlined.ErrorOutline to MaterialTheme.colorScheme.error
            else -> (if (t.upload) Icons.Outlined.North else Icons.Outlined.South) to MaterialTheme.colorScheme.onSurfaceVariant
        }
        Icon(icon, null, Modifier.size(24.dp), tint = tint)
        Spacer(Modifier.width(16.dp))
        Column(Modifier.weight(1f)) {
            Text(t.name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyLarge)
            val total = if (t.total >= 0) Format.bytes(t.total) else "?"
            val line = when (t.state) {
                Transfer.State.Queued -> "Waiting · ${if (t.upload) "to" else "from"} ${t.peerName}"
                Transfer.State.Running -> "${Format.bytes(t.done)} of $total" + if (t.speed > 0) " · ${Format.bytes(t.speed.toLong())}/s" else ""
                Transfer.State.Done -> (if (t.upload) "Sent to " else "Saved in ") + t.where
                Transfer.State.Failed -> t.error ?: "Failed"
                Transfer.State.Cancelled -> "Cancelled"
            }
            Text(line, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodySmall,
                color = if (t.state == Transfer.State.Failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
            if (t.state == Transfer.State.Running || t.state == Transfer.State.Queued) {
                Spacer(Modifier.height(6.dp))
                if (t.total > 0) LinearProgressIndicator({ (t.done.toFloat() / t.total).coerceIn(0f, 1f) }, Modifier.fillMaxWidth())
                else LinearProgressIndicator(Modifier.fillMaxWidth())
            }
        }
        when (t.state) {
            Transfer.State.Running, Transfer.State.Queued -> IconButton(onCancel) { Icon(Icons.Outlined.Close, "Cancel") }
            Transfer.State.Failed, Transfer.State.Cancelled -> IconButton(onRetry) { Icon(Icons.Outlined.Refresh, "Retry") }
            else -> {}
        }
    }
}
