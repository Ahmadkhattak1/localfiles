package app.localfiles.ui

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.ChevronRight
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.outlined.Download
import androidx.compose.material.icons.outlined.FolderOff
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.SelectAll
import androidx.compose.material.icons.outlined.Upload
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.localfiles.AndroidHost
import app.localfiles.Storage
import app.localfiles.core.Format
import app.localfiles.core.RemoteEntry

fun previewable(e: RemoteEntry) = !e.dir &&
    (e.ext in AndroidHost.IMAGE || e.ext in AndroidHost.VIDEO || e.ext in AndroidHost.AUDIO || e.ext == "pdf" || (e.ext in AndroidHost.TEXT && e.size < 2_000_000))

@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun BrowserScreen(m: BrowserModel) {
    val ctx = androidx.compose.ui.platform.LocalContext.current
    val snack = remember { SnackbarHostState() }
    var menu by remember { mutableStateOf(false) }
    var newFolder by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf<List<RemoteEntry>?>(null) }
    val pickFiles = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { if (it.isNotEmpty()) m.upload(it) }
    val pickFolder = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { it?.let(m::uploadTree) }
    val pickSyncFolder = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
        val p = uri?.let { Storage.treeToPath(it) }
        if (uri != null && p == null) m.message = "Pick a folder in this phone's storage"
        if (p != null) m.syncHere(p)
    }
    val list = m.visible()
    val selecting = m.selection.isNotEmpty()
    val searchFocus = remember { FocusRequester() }

    LaunchedEffect(m.message) { m.message?.let { snack.showSnackbar(it); m.message = null } }
    LaunchedEffect(m) { while (true) { kotlinx.coroutines.delay(3000); m.quietRefresh() } }

    Scaffold(
        topBar = {
            Column {
                if (selecting) {
                    TopAppBar(
                        title = { Text("${m.selection.size} selected") },
                        navigationIcon = { IconButton({ m.selection.clear() }) { Icon(Icons.Outlined.Close, "Clear selection") } },
                        actions = {
                            IconButton({ m.selection.clear(); m.selection.addAll(list.map { it.path }) }) { Icon(Icons.Outlined.SelectAll, "Select all") }
                            IconButton({ m.download(m.selected()) }) { Icon(Icons.Outlined.Download, "Download") }
                            if (m.writable && "delete" in m.peer.features) IconButton({ confirmDelete = m.selected() }) { Icon(Icons.Outlined.Delete, "Delete") }
                        },
                        colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.secondaryContainer),
                    )
                } else if (m.searching) {
                    TopAppBar(
                        title = {
                            TextField(m.query, { m.query = it }, placeholder = { Text("Search in ${m.path.substringAfterLast('/').ifEmpty { m.root?.name ?: "" }}") },
                                singleLine = true, modifier = Modifier.fillMaxWidth().focusRequester(searchFocus),
                                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                                keyboardActions = KeyboardActions(onSearch = { m.search() }),
                                colors = TextFieldDefaults.colors(focusedContainerColor = Color.Transparent, unfocusedContainerColor = Color.Transparent))
                        },
                        navigationIcon = { IconButton({ m.back() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Close search") } },
                    )
                    LaunchedEffect(Unit) { kotlinx.coroutines.delay(150); runCatching { searchFocus.requestFocus() } }
                } else {
                    TopAppBar(
                        title = {
                            Column {
                                Text(m.peer.name, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    Text(m.peer.platformLabel, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    Spacer(Modifier.width(8.dp))
                                    EncryptedPill("Encrypted connection")
                                }
                            }
                        },
                        navigationIcon = { IconButton({ Nav.pop() }) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back to devices") } },
                        actions = {
                            IconButton({ m.searching = true }) { Icon(Icons.Outlined.Search, "Search") }
                            Box {
                                IconButton({ menu = true }) { Icon(Icons.Outlined.MoreVert, "More") }
                                DropdownMenu(menu, { menu = false }) {
                                    DropdownMenuItem({ Text("Refresh") }, { menu = false; m.refresh() })
                                    listOf("Sort by name", "Sort by date", "Sort by size").forEachIndexed { i, s ->
                                        DropdownMenuItem({ Text(s) }, { menu = false; m.setSortMode(i) },
                                            trailingIcon = { if (m.sort == i) Icon(Icons.Outlined.CheckCircle, null) })
                                    }
                                    DropdownMenuItem({ Text(if (m.showHidden) "Hide hidden files" else "Show hidden files") }, { menu = false; m.toggleHidden() })
                                    HorizontalDivider()
                                    if (m.writable) {
                                        DropdownMenuItem({ Text("New folder") }, { menu = false; newFolder = true })
                                        DropdownMenuItem({ Text("Send a folder here") }, { menu = false; pickFolder.launch(null) })
                                        if ("manifest" in m.peer.features)
                                            DropdownMenuItem({ Text("Sync this folder with this phone") }, { menu = false; pickSyncFolder.launch(null) })
                                    }
                                    if (m.clipboard) {
                                        HorizontalDivider()
                                        DropdownMenuItem({ Text("Copy ${m.peer.name}'s clipboard") }, { menu = false; m.getClipboard() })
                                        DropdownMenuItem({ Text("Send my clipboard") }, { menu = false; m.sendClipboard() })
                                    }
                                }
                            }
                        },
                    )
                }
                if (m.roots.size > 1 && !selecting) {
                    LazyRow(contentPadding = PaddingValues(horizontal = 12.dp)) {
                        items(m.roots, key = { it.id }) { r ->
                            FilterChip(m.root?.id == r.id, { m.selectRoot(r) }, { Text(r.name) }, Modifier.padding(end = 8.dp),
                                leadingIcon = if (r.readOnly) ({ Icon(Icons.Outlined.Lock, "Read-only", Modifier.size(16.dp)) }) else null)
                        }
                    }
                }
                Breadcrumbs(m)
                TransferBar(m.bannerItems(), onOpenTransfers = { Nav.push(Route.Home(1)) }, onClose = { m.bannerFrom = null })
                if (m.loading) LinearProgressIndicator(Modifier.fillMaxWidth()) else HorizontalDivider()
            }
        },
        floatingActionButton = {
            if (m.writable && !selecting) {
                if (m.st.pendingShare.isNotEmpty()) {
                    ExtendedFloatingActionButton(onClick = { m.sendPending() }, icon = { Icon(Icons.Outlined.Upload, null) },
                        text = { Text("Send ${m.st.pendingShare.size} here") })
                } else {
                    ExtendedFloatingActionButton(onClick = { pickFiles.launch(arrayOf("*/*")) }, icon = { Icon(Icons.Outlined.Upload, null) }, text = { Text("Send here") })
                }
            }
        },
        snackbarHost = { SnackbarHost(snack) },
    ) { pad ->
        Box(Modifier.padding(pad).fillMaxSize()) {
            val err = m.error
            when {
                err != null -> EmptyState(Icons.Outlined.FolderOff, "Can't open this folder", err) {
                    Button({ m.loadRoots() }) { Text("Try again") }
                }
                !m.loading && list.isEmpty() -> EmptyState(
                    if (m.results != null) Icons.Outlined.Search else Icons.Outlined.FolderOff,
                    if (m.results != null) "Nothing found" else "This folder is empty",
                    if (m.results != null) "No file or folder names here contain \"${m.query}\"." else if (m.writable) "Tap Send here to copy files into it." else "")
                else -> {
                    val state = rememberLazyListState()
                    LaunchedEffect(m.path, m.results) { state.scrollToItem(0) }
                    LazyColumn(state = state, contentPadding = PaddingValues(bottom = 96.dp)) {
                        if (m.results != null) item {
                            Text((if (m.truncated) "First " else "") + "${list.size} result${if (list.size == 1) "" else "s"} for \"${m.query}\"",
                                Modifier.padding(16.dp, 10.dp), style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
                        }
                        items(list, key = { it.path }) { e ->
                            EntryRow(m, e, selected = e.path in m.selection,
                                onClick = {
                                    when {
                                        selecting -> m.toggle(e)
                                        e.dir -> m.open(e.path)
                                        previewable(e) -> Nav.push(Route.Preview(m, e))
                                        else -> m.download(listOf(e))
                                    }
                                },
                                onLongClick = { m.toggle(e) })
                        }
                    }
                }
            }
        }
    }

    if (newFolder) {
        TextInputDialog("New folder", "Name", confirm = "Create", onDismiss = { newFolder = false }) { name -> newFolder = false; m.mkdir(name) }
    }
    confirmDelete?.let { items ->
        AlertDialog(
            onDismissRequest = { confirmDelete = null },
            title = { Text("Delete ${if (items.size == 1) "\"${items[0].name}\"" else "${items.size} items"}?") },
            text = { Text("They go to ${m.peer.name}'s trash where it has one; otherwise they're deleted.") },
            confirmButton = { TextButton({ confirmDelete = null; m.delete(items) }) { Text("Delete", color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton({ confirmDelete = null }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun Breadcrumbs(m: BrowserModel) {
    val parts = if (m.path.isEmpty()) emptyList() else m.path.split('/')
    val state = rememberLazyListState()
    LaunchedEffect(m.path) { if (parts.isNotEmpty()) state.animateScrollToItem(parts.size) }
    LazyRow(state = state, contentPadding = PaddingValues(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        item {
            TextButton({ m.open("") }) { Text(m.root?.name ?: "", fontWeight = if (parts.isEmpty()) FontWeight.Bold else FontWeight.Normal) }
        }
        itemsIndexed(parts) { i, name ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Outlined.ChevronRight, null, Modifier.size(18.dp), tint = MaterialTheme.colorScheme.outline)
                TextButton({ m.open(parts.take(i + 1).joinToString("/")) }) {
                    Text(name, fontWeight = if (i == parts.lastIndex) FontWeight.Bold else FontWeight.Normal, maxLines = 1)
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun EntryRow(m: BrowserModel, e: RemoteEntry, selected: Boolean, onClick: () -> Unit, onLongClick: () -> Unit) {
    val bg = if (selected) MaterialTheme.colorScheme.secondaryContainer else Color.Transparent
    Row(
        Modifier.fillMaxWidth().background(bg).combinedClickable(onClick = onClick, onLongClick = onLongClick).padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box {
            EntryIcon(e, m.client, m.root?.id, m.thumbs)
            if (selected) Surface(shape = androidx.compose.foundation.shape.CircleShape, color = MaterialTheme.colorScheme.primary,
                modifier = Modifier.align(Alignment.BottomEnd).size(18.dp)) {
                Icon(Icons.Outlined.CheckCircle, null, tint = MaterialTheme.colorScheme.onPrimary)
            }
        }
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(e.name, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyLarge)
            val sub = buildList {
                if (m.results != null && e.parentPath.isNotEmpty()) add(e.parentPath.replace("/", " › "))
                if (!e.dir) add(Format.bytes(e.size))
                dateText(e.mtime).takeIf { it.isNotEmpty() }?.let { add(it) }
            }.joinToString(" · ")
            if (sub.isNotEmpty()) Text(sub, maxLines = 1, overflow = TextOverflow.Ellipsis,
                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (!e.dir && m.selection.isEmpty()) {
            IconButton({ m.download(listOf(e)) }) { Icon(Icons.Outlined.Download, "Download ${e.name}", tint = MaterialTheme.colorScheme.onSurfaceVariant) }
        }
    }
}
