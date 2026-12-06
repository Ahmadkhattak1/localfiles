package app.localfiles.ui

import androidx.compose.foundation.layout.Arrangement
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.SyncAlt
import androidx.compose.material.icons.outlined.Sync
import androidx.compose.material3.Card
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.localfiles.LocalFilesApp
import app.localfiles.Storage

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SyncScreen(modifier: Modifier) {
    val st = LocalFilesApp.state
    val sync = st.sync
    Scaffold(modifier = modifier, topBar = { TopAppBar(title = { Text("Folder sync") }) }) { pad ->
        if (sync.pairs.isEmpty()) {
            EmptyState(Icons.Outlined.Sync, "No synced folders",
                "Keep a folder on this phone and a folder on another device the same, both ways.\n\n" +
                    "Open a device under Devices, go into the folder you want, then choose ⋮ › Sync this folder with this phone and pick a folder here." +
                    if (!Storage.hasAllFiles(st.app)) "\n\nSync needs file access: turn it on under This phone." else "",
                Modifier.padding(pad))
            return@Scaffold
        }
        LazyColumn(Modifier.padding(pad).fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item {
                Text("Synced every 30 seconds while LocalFiles is open and the other device is on this network. Deleted files go to the trash there, or are removed here.",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            items(sync.pairs, key = { it.id }) { p ->
                Card(shape = RoundedCornerShape(16.dp)) {
                    Column(Modifier.padding(16.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Outlined.Folder, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.primary)
                            Spacer(Modifier.width(8.dp))
                            Text(p.localPath.removePrefix(Storage.internal.path).trimStart('/').ifEmpty { "Internal storage" },
                                style = MaterialTheme.typography.titleSmall)
                        }
                        Icon(Icons.Outlined.SyncAlt, null, Modifier.padding(start = 2.dp, top = 4.dp, bottom = 4.dp).size(16.dp),
                            tint = MaterialTheme.colorScheme.outline)
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Outlined.Folder, null, Modifier.size(20.dp), tint = MaterialTheme.colorScheme.tertiary)
                            Spacer(Modifier.width(8.dp))
                            Text(p.remoteLabel, style = MaterialTheme.typography.titleSmall)
                        }
                        Spacer(Modifier.height(8.dp))
                        Text(sync.status[p.id] ?: p.lastResult.ifEmpty { "Not synced yet" } +
                            if (p.lastRun > 0) " · ${dateText(p.lastRun)}" else "",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                            TextButton({ sync.remove(p) }) { Text("Stop syncing") }
                            Spacer(Modifier.width(8.dp))
                            OutlinedButton({ sync.syncNow(p) }) { Text("Sync now") }
                        }
                    }
                }
            }
        }
    }
}
