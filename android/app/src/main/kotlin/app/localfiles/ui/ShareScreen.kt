package app.localfiles.ui

import android.Manifest
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.LockOpen
import androidx.compose.material.icons.outlined.VerifiedUser
import androidx.compose.material.icons.outlined.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.localfiles.LocalFilesApp
import app.localfiles.RootSetting
import app.localfiles.Storage
import kotlinx.coroutines.delay
import java.util.UUID

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ShareScreen(modifier: Modifier) {
    val st = LocalFilesApp.state
    val ctx = LocalContext.current
    var tick by remember { mutableIntStateOf(0) } // re-reads settings after edits and permission changes
    var hasAccess by remember { mutableStateOf(Storage.hasAllFiles(ctx)) }
    var editName by remember { mutableStateOf(false) }
    var editPin by remember { mutableStateOf(false) }
    val legacyPerm = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { hasAccess = Storage.hasAllFiles(ctx) }
    val addFolder = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        val path = uri?.let { Storage.treeToPath(it) } ?: return@rememberLauncherForActivityResult
        val current = st.settings.roots ?: Storage.volumes(ctx).take(1)
        if (current.none { it.path == path }) {
            st.settings.roots = current + RootSetting(UUID.randomUUID().toString().take(8), path.substringAfterLast('/'), path, false)
            st.applyServerSettings(); tick++
        }
    }
    // Pick up "All files access" when the user comes back from Settings.
    LaunchedEffect(Unit) {
        while (true) { hasAccess = Storage.hasAllFiles(ctx); delay(1000) }
    }
    val server = st.server
    st.connectedVersion; st.trustedVersion; tick

    Column(modifier.fillMaxSize()) {
        TopAppBar(title = { Text("This phone") })
        Column(Modifier.verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Card(shape = RoundedCornerShape(20.dp), colors = CardDefaults.cardColors(
                containerColor = if (server != null) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.surfaceContainerHigh)) {
                Column(Modifier.padding(20.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("Share this phone", style = MaterialTheme.typography.titleLarge)
                            Text(if (server != null) "Your other devices can see the folders below" else "Off. Turn on to reach this phone's files from your computer.",
                                style = MaterialTheme.typography.bodyMedium)
                        }
                        Switch(server != null, { on -> if (on) st.startSharing() else st.stopSharing() })
                    }
                    st.serverError?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(top = 8.dp)) }
                    if (server != null) {
                        Spacer(Modifier.height(16.dp))
                        Text("PIN", style = MaterialTheme.typography.labelLarge)
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(st.settings.pin, fontSize = 40.sp, fontWeight = FontWeight.Bold, letterSpacing = 6.sp, fontFamily = FontFamily.Monospace)
                            Spacer(Modifier.width(8.dp))
                            IconButton({ editPin = true }) { Icon(Icons.Outlined.Edit, "Change PIN") }
                        }
                        Text("Address: " + st.discovery.localAddresses().joinToString(", ") { "$it:${server.port}" },
                            style = MaterialTheme.typography.bodyMedium)
                        Text("Encrypted. Fingerprint ${st.identity.fingerprint.take(16).chunked(4).joinToString(" ")}…",
                            style = MaterialTheme.typography.bodySmall)
                        val clients = server.connectedClients
                        if (clients.isNotEmpty()) Text("Connected: " + clients.joinToString(", "), style = MaterialTheme.typography.bodySmall,
                            modifier = Modifier.padding(top = 4.dp))
                    }
                }
            }

            if (!hasAccess) {
                Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer)) {
                    Column(Modifier.padding(16.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Outlined.Warning, null)
                            Spacer(Modifier.width(8.dp))
                            Text("Allow access to files", style = MaterialTheme.typography.titleMedium)
                        }
                        Text("To share this phone's storage and sync folders, LocalFiles needs \"All files access\". It only uses it to serve the folders you choose, to your own devices.",
                            style = MaterialTheme.typography.bodyMedium, modifier = Modifier.padding(vertical = 8.dp))
                        Button({
                            val i = Storage.allFilesIntent(ctx)
                            if (i != null) runCatching { ctx.startActivity(i) }
                            else legacyPerm.launch(arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE))
                        }) { Text("Allow") }
                    }
                }
            }

            Section("Device name") {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(st.settings.deviceName, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
                    TextButton({ editName = true }) { Text("Change") }
                }
            }

            Section("Shared folders") {
                val roots = st.settings.roots ?: Storage.volumes(ctx).take(1)
                for (r in roots) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Outlined.Folder, null, tint = MaterialTheme.colorScheme.primary)
                        Spacer(Modifier.width(12.dp))
                        Column(Modifier.weight(1f)) {
                            Text(r.name, style = MaterialTheme.typography.bodyLarge)
                            Text(if (r.readOnly) "Read-only: others can download, not change" else "Others can download, send and delete",
                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        IconButton({
                            st.settings.roots = roots.map { if (it.id == r.id) it.copy(readOnly = !it.readOnly) else it }
                            st.applyServerSettings(); tick++
                        }) { Icon(if (r.readOnly) Icons.Outlined.Lock else Icons.Outlined.LockOpen, if (r.readOnly) "Make writable" else "Make read-only") }
                        IconButton({
                            st.settings.roots = roots.filter { it.id != r.id }
                            st.applyServerSettings(); tick++
                        }) { Icon(Icons.Outlined.Delete, "Stop sharing ${r.name}") }
                    }
                }
                if (roots.isEmpty()) Text("Nothing is shared. Add a folder.", style = MaterialTheme.typography.bodyMedium)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton({ addFolder.launch(null) }, enabled = hasAccess) {
                        Icon(Icons.Outlined.Add, null, Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("Add folder")
                    }
                    val vols = Storage.volumes(ctx).filter { v -> roots.none { it.path == v.path } }
                    if (vols.isNotEmpty()) OutlinedButton({ st.settings.roots = roots + vols.first(); st.applyServerSettings(); tick++ }) {
                        Text("Add ${vols.first().name}")
                    }
                }
            }

            Section("Clipboard") {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Let my devices read and set this phone's clipboard (while LocalFiles is open)",
                        Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
                    Switch(st.settings.clipboardShare, { st.settings.clipboardShare = it; st.applyServerSettings(); tick++ })
                }
            }

            Section("Trusted devices") {
                val trusted = server?.trusted ?: st.settings.trustedDevices
                if (trusted.isEmpty()) Text("Devices you tick \"Trust this device\" on show up here. They connect without the PIN.",
                    style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                for (d in trusted) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Outlined.VerifiedUser, null, tint = MaterialTheme.colorScheme.primary)
                        Spacer(Modifier.width(12.dp))
                        Column(Modifier.weight(1f)) {
                            Text(d.clientName, style = MaterialTheme.typography.bodyLarge)
                            Text("Last seen ${dateText(d.lastSeen)}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        TextButton({
                            if (server != null) server.removeTrusted(d.clientId)
                            else st.settings.trustedDevices = st.settings.trustedDevices.filter { it.clientId != d.clientId }
                            tick++
                        }) { Text("Remove") }
                    }
                }
            }

            if (st.activityLog.isNotEmpty()) Section("Activity") {
                for (line in st.activityLog.take(15)) Text(line, style = MaterialTheme.typography.bodySmall)
            }
            Spacer(Modifier.height(24.dp))
        }
    }

    if (editName) TextInputDialog("Device name", "Name", st.settings.deviceName, "Save", { editName = false }) {
        st.settings.deviceName = it; st.applyServerSettings(); editName = false; tick++
    }
    if (editPin) TextInputDialog("Change PIN", "New PIN (4 or more characters)", "", "Save", { editPin = false }) {
        if (it.length >= 4) { st.settings.pin = it; st.applyServerSettings(); tick++ }
        editPin = false
    }
}

@Composable
private fun Section(title: String, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(title, style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
        content()
        HorizontalDivider(Modifier.padding(top = 8.dp))
    }
}
