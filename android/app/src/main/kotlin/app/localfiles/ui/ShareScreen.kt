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
import java.io.File
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.round
import java.util.UUID
import android.media.ThumbnailUtils
import android.util.Size
import androidx.activity.result.PickVisualMediaRequest
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridItemSpanScope
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.outlined.NoteAdd
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.produceState
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.style.TextOverflow
import app.localfiles.AndroidHost
import app.localfiles.core.Format
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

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

    val files = remember(st.sharedVersion, tick / 5) { sharedFiles(st.sharedDir) }
    val selected = remember { mutableStateListOf<String>() }
    var showSettings by remember { mutableStateOf(false) }
    var confirmRemove by remember { mutableStateOf(false) }
    val pickMedia = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) { st.addToShared(it) }
    val pickFiles = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { st.addToShared(it) }
    val full: LazyGridItemSpanScope.() -> GridItemSpan = { GridItemSpan(maxLineSpan) }

    Column(modifier.fillMaxSize()) {
        TopAppBar(title = {
            Row(verticalAlignment = Alignment.CenterVertically) { Text("This phone"); Spacer(Modifier.width(10.dp)); EncryptedPill() }
        })
        if (selected.isNotEmpty()) {
            Surface(color = MaterialTheme.colorScheme.secondaryContainer, modifier = Modifier.fillMaxWidth()) {
                Row(Modifier.padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    IconButton({ selected.clear() }) { Icon(Icons.Outlined.Close, "Cancel") }
                    Text("${selected.size} selected", Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                    TextButton({ selected.clear(); selected.addAll(files.map { it.path }) }) { Text("All") }
                    TextButton({ st.saveToGallery(files.filter { it.path in selected }); selected.clear() }) { Text("Save to Gallery") }
                    TextButton({ confirmRemove = true }) { Text("Remove", color = MaterialTheme.colorScheme.error) }
                }
            }
        }
        val grid = rememberLazyGridState()
        // Press and hold a tile, then drag: every tile from there to your finger is selected
        // (or unselected, if the first was already selected), like Google Photos.
        val dragSelect = Modifier.pointerInput(files) {
            var anchor: Int? = null
            var base = emptySet<String>()
            var adds = true
            fun indexAt(p: Offset): Int? {
                val hit = grid.layoutInfo.visibleItemsInfo.firstOrNull { IntRect(it.offset, it.size).contains(p.round()) } ?: return null
                val key = hit.key as? String ?: return null
                return files.indexOfFirst { it.path == key }.takeIf { it >= 0 }
            }
            detectDragGesturesAfterLongPress(
                onDragStart = { p ->
                    anchor = indexAt(p)
                    anchor?.let { i -> base = selected.toSet(); adds = files[i].path !in base; if (adds) selected.add(files[i].path) else selected.remove(files[i].path) }
                },
                onDrag = { change, _ ->
                    val a = anchor ?: return@detectDragGesturesAfterLongPress
                    val b = indexAt(change.position) ?: return@detectDragGesturesAfterLongPress
                    val run = files.subList(minOf(a, b), maxOf(a, b) + 1).map { it.path }.toSet()
                    val next = if (adds) base + run else base - run
                    selected.clear(); selected.addAll(files.map { it.path }.filter { it in next })
                },
                onDragEnd = { anchor = null },
                onDragCancel = { anchor = null },
            )
        }
        LazyVerticalGrid(GridCells.Adaptive(104.dp), modifier = dragSelect, state = grid, contentPadding = PaddingValues(16.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {

            // Sharing on/off, with what other devices need
            item(span = full) {
                Card(shape = RoundedCornerShape(20.dp), colors = CardDefaults.cardColors(
                    containerColor = if (server != null) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.surfaceContainerHigh)) {
                    Row(Modifier.padding(horizontal = 20.dp, vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("Share this phone", style = MaterialTheme.typography.titleMedium)
                            if (server != null) Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("PIN", style = MaterialTheme.typography.bodyMedium)
                                Spacer(Modifier.width(6.dp))
                                Text(st.settings.pin, fontWeight = FontWeight.Bold, letterSpacing = 2.sp, fontFamily = FontFamily.Monospace)
                            } else Text("Off", style = MaterialTheme.typography.bodyMedium)
                        }
                        Switch(server != null, { on -> if (on) st.startSharing() else st.stopSharing() })
                    }
                    st.serverError?.let { Text(it, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(start = 20.dp, end = 20.dp, bottom = 12.dp)) }
                }
            }

            // Add
            item(span = full) {
                Row(Modifier.padding(top = 6.dp), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    AddTile("Photos & videos", Icons.Outlined.PhotoLibrary, Modifier.weight(1f)) {
                        pickMedia.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo))
                    }
                    AddTile("Files", Icons.Outlined.NoteAdd, Modifier.weight(1f)) { pickFiles.launch(arrayOf("*/*")) }
                }
            }
            st.importProgress?.let { (done, total) ->
                item(span = full) {
                    Column {
                        Text("Adding $done of $total…", style = MaterialTheme.typography.bodyMedium)
                        LinearProgressIndicator({ done / total.coerceAtLeast(1).toFloat() }, Modifier.fillMaxWidth().padding(top = 4.dp))
                    }
                }
            }

            // What's shared
            item(span = full) {
                Row(Modifier.padding(top = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(if (files.isEmpty()) "Shared files" else "Shared files · ${files.size} · ${Format.bytes(files.sumOf { it.length() })}",
                        Modifier.weight(1f), style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.primary)
                    if (files.isNotEmpty() && selected.isEmpty()) Text("Tap or hold and drag to select", style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            if (files.isEmpty()) item(span = full) {
                Text("Nothing shared yet.", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            items(files, key = { it.path }) { f ->
                FileTile(f, selected = f.path in selected, isNew = f.path in st.recentlyAdded) {
                    if (f.path in selected) selected.remove(f.path) else selected.add(f.path)
                }
            }

            // Everything else, out of the way
            item(span = full) {
                Column(Modifier.padding(top = 16.dp)) {
                    HorizontalDivider()
                    Row(Modifier.fillMaxWidth().clickable { showSettings = !showSettings }.padding(vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Outlined.Settings, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                        Spacer(Modifier.width(12.dp))
                        Text("Settings", Modifier.weight(1f), style = MaterialTheme.typography.titleSmall)
                        Text("Name, PIN, folders, devices", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Icon(if (showSettings) Icons.Outlined.ExpandLess else Icons.Outlined.ExpandMore, null)
                    }
                }
            }
            if (showSettings) item(span = full) {
                Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    // Save received photos to the gallery
                    Column {
                        SectionHeader("Received photos and videos", "Received photos and videos" to "Photos and videos your other devices send to this phone are also saved to your Gallery, in Pictures › LocalFiles and Movies › LocalFiles.") {
                            Switch(st.settings.saveToGallery, { st.settings.saveToGallery = it; tick++ })
                        }
                        Text(if (st.settings.saveToGallery) "Also saved to your Gallery" else "Kept in Shared files only",
                            style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        HorizontalDivider(Modifier.padding(top = 8.dp))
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

                    if (!hasAccess) {
                        Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer)) {
                            Column(Modifier.padding(16.dp)) {
                                Text("To share more of this phone's storage, allow \"All files access\".", style = MaterialTheme.typography.bodyMedium)
                                Button({
                                    val i = Storage.allFilesIntent(ctx)
                                    if (i != null) runCatching { ctx.startActivity(i) }
                                    else legacyPerm.launch(arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE, Manifest.permission.WRITE_EXTERNAL_STORAGE))
                                }, Modifier.padding(top = 8.dp)) { Text("Allow") }
                            }
                        }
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
                }
            }
        }
    }

    if (confirmRemove) AlertDialog(
        onDismissRequest = { confirmRemove = false },
        title = { Text("Remove ${selected.size} from this phone?") },
        text = { Text("Your other devices won't see them any more. Your Gallery isn't affected.") },
        confirmButton = {
            TextButton({ st.removeShared(files.filter { it.path in selected }); selected.clear(); confirmRemove = false }) {
                Text("Remove", color = MaterialTheme.colorScheme.error)
            }
        },
        dismissButton = { TextButton({ confirmRemove = false }) { Text("Cancel") } },
    )

    if (editName) TextInputDialog("Device name", "Name", st.settings.deviceName, "Save", { editName = false }) {
        st.settings.deviceName = it; st.applyServerSettings(); editName = false; tick++
    }
    if (editPin) TextInputDialog("Change PIN", "New PIN (4 or more characters)", "", "Save", { editPin = false }) {
        if (it.length >= 4) { st.settings.pin = it; st.applyServerSettings(); tick++ }
        editPin = false
    }
}

/** Files in the Shared files folder, newest first (skips ones still being copied in). */
private fun sharedFiles(dir: File): List<File> =
    (dir.listFiles() ?: emptyArray()).filter { !it.name.startsWith(".") }.sortedByDescending { it.lastModified() }

@Composable
private fun AddTile(label: String, icon: ImageVector, modifier: Modifier, onClick: () -> Unit) {
    Surface(onClick = onClick, shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.primaryContainer,
        modifier = modifier.heightIn(min = 84.dp)) {
        Column(Modifier.padding(12.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
            Icon(icon, null, Modifier.size(26.dp), tint = MaterialTheme.colorScheme.onPrimaryContainer)
            Spacer(Modifier.height(6.dp))
            Text(label, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onPrimaryContainer,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** A square preview of a shared file; tap to select it. */
@Composable
private fun FileTile(f: File, selected: Boolean, isNew: Boolean, onClick: () -> Unit) {
    val thumb by produceState<ImageBitmap?>(null, f.path, f.lastModified()) {
        value = withContext(Dispatchers.IO) {
            runCatching {
                val ext = f.extension.lowercase()
                when (ext) {
                    in AndroidHost.IMAGE -> ThumbnailUtils.createImageThumbnail(f, Size(256, 256), null)
                    in AndroidHost.VIDEO -> ThumbnailUtils.createVideoThumbnail(f, Size(256, 256), null)
                    else -> null
                }?.asImageBitmap()
            }.getOrNull()
        }
    }
    val shape = RoundedCornerShape(12.dp)
    Box(Modifier.aspectRatio(1f).clip(shape).background(MaterialTheme.colorScheme.surfaceContainerHigh)
        .then(if (selected) Modifier.border(BorderStroke(3.dp, MaterialTheme.colorScheme.primary), shape) else Modifier)
        .clickable(onClick = onClick)) {
        val t = thumb
        if (t != null) {
            Image(t, f.name, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
        } else {
            Column(Modifier.fillMaxSize().padding(8.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                Icon(if (f.isDirectory) Icons.Outlined.Folder else Icons.Outlined.Description, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                Spacer(Modifier.height(4.dp))
                Text(f.name, style = MaterialTheme.typography.labelSmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
        }
        if (isNew && !selected) Text("New", Modifier.align(Alignment.TopStart).padding(6.dp)
            .background(MaterialTheme.colorScheme.primary, RoundedCornerShape(50)).padding(horizontal = 6.dp, vertical = 1.dp),
            style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onPrimary)
        if (selected) Icon(Icons.Outlined.CheckCircle, "Selected", Modifier.align(Alignment.TopEnd).padding(6.dp)
            .background(Color.White, RoundedCornerShape(50)), tint = MaterialTheme.colorScheme.primary)
    }
}
