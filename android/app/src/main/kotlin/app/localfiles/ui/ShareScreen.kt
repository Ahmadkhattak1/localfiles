package app.localfiles.ui

import android.Manifest
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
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
import androidx.compose.material.icons.outlined.ExpandLess
import androidx.compose.material.icons.outlined.ExpandMore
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
    var tick by remember { mutableIntStateOf(0) } // re-reads settings after edits
    var hasAccess by remember { mutableStateOf(Storage.hasAllFiles(ctx)) }
    var editName by remember { mutableStateOf(false) }
    var editPin by remember { mutableStateOf(false) }
    var showAddress by remember { mutableStateOf(false) }
    var showActivity by remember { mutableStateOf(false) }
    val legacyPerm = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { hasAccess = Storage.hasAllFiles(ctx) }
    val addFolder = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        val path = uri?.let { Storage.treeToPath(it) } ?: return@rememberLauncherForActivityResult
        val current = st.settings.roots ?: Storage.volumes(ctx).take(1)
        if (current.none { it.path == path }) {
            st.settings.roots = current + RootSetting(UUID.randomUUID().toString().take(8), path.substringAfterLast('/'), path, false)
            st.applyServerSettings(); tick++
        }
    }
    // Pick up "All files access" when the user comes back from Settings, and refresh who's connected.
    LaunchedEffect(Unit) {
        while (true) { hasAccess = Storage.hasAllFiles(ctx); delay(1000); tick++ }
    }
    val server = st.server
    st.connectedVersion; st.trustedVersion; tick

    Column(modifier.fillMaxSize()) {
        TopAppBar(title = {
            Row(verticalAlignment = Alignment.CenterVertically) { Text("This phone"); Spacer(Modifier.width(10.dp)); EncryptedPill() }
        })
        Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {

            // Sharing on/off
            Card(shape = RoundedCornerShape(20.dp), colors = CardDefaults.cardColors(
                containerColor = if (server != null) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.surfaceContainerHigh)) {
                Row(Modifier.padding(20.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("Share this phone", style = MaterialTheme.typography.titleLarge)
                        Text(if (server != null) "On. Your devices can open the folders below." else "Off. Turn on to reach this phone's files from your other devices.",
                            style = MaterialTheme.typography.bodyMedium)
                    }
                    Switch(server != null, { on -> if (on) st.startSharing() else st.stopSharing() })
                }
                st.serverError?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(start = 20.dp, end = 20.dp, bottom = 16.dp)) }
            }

            if (!hasAccess) {
                Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer)) {
                    Column(Modifier.padding(16.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(Icons.Outlined.Warning, null); Spacer(Modifier.width(8.dp))
                            Text("Allow access to files", style = MaterialTheme.typography.titleMedium)
                        }
                        Text("To share this phone's storage and sync folders, LocalFiles needs \"All files access\". It only serves the folders you choose, to your own devices.",
                            style = MaterialTheme.typography.bodyMedium, modifier = Modifier.padding(vertical = 8.dp))
                        Button({
                            val i = Storage.allFilesIntent(ctx)
                            if (i != null) runCatching { ctx.startActivity(i) }
                            else legacyPerm.launch(arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE))
                        }) { Text("Allow") }
                    }
                }
            }

            // This device: name and PIN
            Column {
                SectionHeader("This device")
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("Name", Modifier.width(56.dp), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text(st.settings.deviceName, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
                    InfoButton("Name", "This is how the phone shows up on your other devices.")
                    TextButton({ editName = true }) { Text("Change") }
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("PIN", Modifier.width(56.dp), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text(st.settings.pin, Modifier.weight(1f), fontSize = 28.sp, fontWeight = FontWeight.Bold, letterSpacing = 4.sp, fontFamily = FontFamily.Monospace)
                    InfoButton("PIN", "Another device needs this PIN to connect the first time. If it ticks \"Trust this device\", it won't need it again. Changing the PIN signs out everyone who isn't trusted.")
                    TextButton({ editPin = true }) { Text("Change") }
                }
                if (server != null) {
                    Row(Modifier.fillMaxWidth().clickable { showAddress = !showAddress }.padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text("Address and certificate", Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Icon(if (showAddress) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null)
                    }
                    if (showAddress) {
                        Text(st.discovery.localAddresses().joinToString("\n") { "$it:${server.port}" }, style = MaterialTheme.typography.bodyMedium)
                        Text("Fingerprint " + st.identity.fingerprint.chunked(4).take(8).joinToString(" ") + "…",
                            style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
                        Text("Use the address with Add by address on a device that doesn't find this phone by itself.",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                HorizontalDivider(Modifier.padding(top = 8.dp))
            }

            // Shared folders
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                SectionHeader("Shared folders", "Shared folders" to "Your devices can only see these folders. A locked folder is read-only: others can download from it but not add, change or delete anything.")
                val roots = st.settings.roots ?: Storage.volumes(ctx).take(1)
                for (r in roots) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Outlined.Folder, null, tint = MaterialTheme.colorScheme.primary)
                        Spacer(Modifier.width(12.dp))
                        Column(Modifier.weight(1f)) {
                            Text(r.name, style = MaterialTheme.typography.bodyLarge)
                            Text(if (r.readOnly) "Read-only" else "Read and write", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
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
                HorizontalDivider(Modifier.padding(top = 8.dp))
            }

            // Clipboard
            Column {
                SectionHeader("Clipboard", "Clipboard" to "When on, text you copy here is sent to your connected devices that also share their clipboard, and they can send text to this phone. Android only allows this while LocalFiles is open.") {
                    Switch(st.settings.clipboardShare, { st.settings.clipboardShare = it; st.applyServerSettings(); tick++ })
                }
                Text(if (st.settings.clipboardShare) "Shared with your connected devices" else "Off",
                    style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                HorizontalDivider(Modifier.padding(top = 8.dp))
            }

            // Connected now
            if (server != null) Column {
                SectionHeader("Connected now")
                val clients = server.connectedClients
                Text(if (clients.isEmpty()) "No one is using this phone's files right now." else clients.joinToString("\n"),
                    style = MaterialTheme.typography.bodyMedium, color = if (clients.isEmpty()) MaterialTheme.colorScheme.onSurfaceVariant else Green)
                HorizontalDivider(Modifier.padding(top = 8.dp))
            }

            // Trusted devices
            Column {
                SectionHeader("Trusted devices", "Trusted devices" to "These devices connect without the PIN. If you remove one, it's signed out at once and needs the PIN again.")
                val trusted = server?.trusted ?: st.settings.trustedDevices
                if (trusted.isEmpty()) Text("None yet.", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                for (d in trusted) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Outlined.VerifiedUser, null, tint = Green)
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
                HorizontalDivider(Modifier.padding(top = 8.dp))
            }

            // Recent activity, collapsed
            if (st.activityLog.isNotEmpty()) Column {
                Row(Modifier.fillMaxWidth().clickable { showActivity = !showActivity }.padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text("Recent activity", Modifier.weight(1f), style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
                    Icon(if (showActivity) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null)
                }
                if (showActivity) for (line in st.activityLog.take(20)) Text(line, style = MaterialTheme.typography.bodySmall)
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
