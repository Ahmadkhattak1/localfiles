package app.localfiles.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.material.icons.outlined.PhoneAndroid
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.TextButton
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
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
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Computer
import androidx.compose.material.icons.outlined.MoreVert
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Upload
import androidx.compose.material.icons.outlined.VerifiedUser
import androidx.compose.material.icons.outlined.WifiFind
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.localfiles.AppState
import app.localfiles.LocalFilesApp
import app.localfiles.core.PeerInfo
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DevicesScreen(modifier: Modifier) {
    val st = LocalFilesApp.state
    val scope = rememberCoroutineScope()
    val snack = remember { SnackbarHostState() }
    var adding by remember { mutableStateOf(false) }
    var addError by remember { mutableStateOf<String?>(null) }
    var pinFor by remember { mutableStateOf<PeerInfo?>(null) }
    var pinBusy by remember { mutableStateOf(false) }
    var pinError by remember { mutableStateOf<String?>(null) }
    var connecting by remember { mutableStateOf<String?>(null) }
    st.connectedHere // refresh with the check-ins
    // Connected devices first, then the rest by name.
    val peers = st.discovery.peers.values.sortedWith(compareBy({ !(st.connected[it.id] == true || it.id in st.connectedHere) }, { it.name.lowercase() }))
    // Devices signed in to this phone that discovery hasn't found (yet).
    val incoming = st.server?.connectedList.orEmpty().filter { c -> peers.none { it.id == c.id || it.address == c.address } }
    st.trustedVersion // re-read trusted keys when they change

    fun open(p: PeerInfo) {
        connecting = p.id
        scope.launch {
            when (val r = st.connect(p)) {
                is AppState.SignIn.Ok -> Nav.browse(p, r.client)
                AppState.SignIn.NeedPin -> { pinError = null; pinFor = p }
                is AppState.SignIn.Failed -> snack.showSnackbar(r.message)
            }
            connecting = null
        }
    }

    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("Devices"); Spacer(Modifier.width(10.dp)); EncryptedPill()
                    }
                },
                actions = {
                    IconButton({ st.discovery.refresh() }) { Icon(Icons.Outlined.Refresh, "Refresh") }
                    IconButton({ st.discovery.scan() }, enabled = !st.discovery.scanning) { Icon(Icons.Outlined.WifiFind, "Scan network") }
                    IconButton({ addError = null; adding = true }) { Icon(Icons.Outlined.Add, "Add by address") }
                },
            )
        },
        snackbarHost = { SnackbarHost(snack) },
    ) { pad ->
        // On tablets the list stays a readable width, centered.
        Column(Modifier.padding(pad).fillMaxSize().wrapContentWidth().widthIn(max = 720.dp)) {
            if (st.pendingShare.isNotEmpty()) {
                Surface(color = MaterialTheme.colorScheme.primaryContainer, modifier = Modifier.fillMaxWidth()) {
                    Row(Modifier.padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Outlined.Upload, null)
                        Spacer(Modifier.width(12.dp))
                        Text("Pick a device, then the folder to send ${st.pendingShare.size} file${if (st.pendingShare.size == 1) "" else "s"} to.",
                            Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
                        IconButton({ st.pendingShare = emptyList() }) { Icon(Icons.Outlined.Close, "Cancel sending") }
                    }
                }
            }
            if (st.pendingShare.isEmpty()) {
                ActionTile("Share files from this phone", Icons.Outlined.PhoneAndroid,
                    Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 8.dp),
                    MaterialTheme.colorScheme.primaryContainer, MaterialTheme.colorScheme.onPrimaryContainer) { Nav.home(3) }
            }
            if (st.discovery.scanning) LinearProgressIndicator(Modifier.fillMaxWidth().padding(top = 8.dp))
            st.discovery.error?.let {
                Text(it, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }
            if (peers.isEmpty() && incoming.isEmpty()) {
                EmptyState(Icons.Outlined.WifiFind, "Looking for devices…",
                    "Open LocalFiles on your other devices and turn on sharing. They show up here when they're on the same Wi-Fi.") {
                    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button({ st.discovery.scan() }, Modifier.fillMaxWidth(), enabled = !st.discovery.scanning) {
                            Text(if (st.discovery.scanning) "Scanning…" else "Scan network", maxLines = 1)
                        }
                        OutlinedButton({ addError = null; adding = true }, Modifier.fillMaxWidth()) { Text("Add by address", maxLines = 1) }
                    }
                }
            } else {
                LazyColumn(contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    val live = peers.filter { st.connected[it.id] == true || it.id in st.connectedHere }
                    val others = peers - live.toSet()
                    if (live.isNotEmpty() || incoming.isNotEmpty()) item { SectionLabel("Connected") }
                    items(incoming, key = { "in:" + (it.id ?: it.address) }) { c ->
                        Card(Modifier.fillMaxWidth().clickable {
                            connecting = c.address
                            scope.launch {
                                val err = st.discovery.addManual(c.address)
                                val p = st.discovery.peers.values.firstOrNull { it.id == c.id || it.address == c.address }
                                connecting = null
                                if (err == null && p != null) open(p)
                                else snack.showSnackbar("${c.name} didn't answer at ${c.address}. Turn on sharing there to open it from here.")
                            }
                        }, shape = RoundedCornerShape(16.dp), colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow)) {
                            Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                                Surface(shape = RoundedCornerShape(12.dp), color = GreenBg) {
                                    Icon(Icons.Outlined.Computer, null, Modifier.padding(10.dp).size(28.dp), tint = Green)
                                }
                                Spacer(Modifier.width(16.dp))
                                Column(Modifier.weight(1f)) {
                                    Text(c.name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    Spacer(Modifier.height(4.dp))
                                    Row(verticalAlignment = Alignment.CenterVertically) {
                                        LinkChip("↙ Connected to you"); Spacer(Modifier.width(8.dp))
                                        Text(c.address, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                                    }
                                }
                                if (connecting == c.address) CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                            }
                        }
                    }
                    items(live, key = { it.id }) { p -> PeerItem(p, st, connecting == p.id, { open(p) }) }
                    if (others.isNotEmpty()) item { SectionLabel(if (live.isEmpty() && incoming.isEmpty()) "Devices nearby" else "Other devices") }
                    items(others, key = { it.id }) { p -> PeerItem(p, st, connecting == p.id, { open(p) }) }
                    // Found or connected: finding more is a small row, not the big buttons.
                    item {
                        Row(Modifier.fillMaxWidth().padding(top = 4.dp), horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterHorizontally)) {
                            OutlinedButton({ st.discovery.scan() }, enabled = !st.discovery.scanning, contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp)) {
                                Icon(Icons.Outlined.WifiFind, null, Modifier.size(18.dp)); Spacer(Modifier.width(6.dp))
                                Text(if (st.discovery.scanning) "Scanning…" else "Scan network", maxLines = 1)
                            }
                            OutlinedButton({ addError = null; adding = true }, contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp)) {
                                Icon(Icons.Outlined.Add, null, Modifier.size(18.dp)); Spacer(Modifier.width(6.dp))
                                Text("Add by address", maxLines = 1)
                            }
                        }
                    }
                }
            }
        }
    }

    if (adding) {
        var busy by remember { mutableStateOf(false) }
        TextInputDialog("Add a device", "Address, like 192.168.1.20", confirm = if (busy) "Checking…" else "Add",
            onDismiss = { adding = false }) { addr ->
            busy = true
            scope.launch {
                val err = st.discovery.addManual(addr)
                busy = false
                if (err == null) adding = false else { adding = false; snack.showSnackbar(err) }
            }
        }
    }

    pinFor?.let { p ->
        PinDialog(p.name, pinBusy, pinError, onDismiss = { pinFor = null }) { pin, rememberMe ->
            pinBusy = true
            scope.launch {
                when (val r = st.login(p, pin, rememberMe)) {
                    is AppState.SignIn.Ok -> { pinFor = null; Nav.browse(p, r.client) }
                    is AppState.SignIn.Failed -> pinError = r.message
                    else -> {}
                }
                pinBusy = false
            }
        }
    }
}

@Composable
private fun LinkChip(text: String) {
    Surface(shape = RoundedCornerShape(50), color = GreenBg) {
        Text(text, Modifier.padding(horizontal = 8.dp, vertical = 2.dp), style = MaterialTheme.typography.labelMedium, color = Green, maxLines = 1)
    }
}

@Composable
private fun SectionLabel(text: String) {
    Text(text, Modifier.padding(start = 4.dp, top = 6.dp), style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)
}

/** A device card that says in plain words which way files can go. */
@Composable
private fun PeerItem(p: PeerInfo, st: AppState, busy: Boolean, onClick: () -> Unit) {
    val to = st.connected[p.id] == true
    val from = p.id in st.connectedHere
    val status = when {
        to && from -> "⇄ Both ways"
        to -> "✓ Connected"
        from -> "↙ Connected to you"
        else -> ""
    }
    val error = st.connectErrors[p.id]?.takeIf { !to && it != "PIN needed" }?.let { "Can't connect: $it" } ?: ""
    DeviceCard(p, trusted = st.settings.peerKey(p.id) != null, status = status, error = error, busy = busy, onClick = onClick,
        onForget = { st.forgetPeer(p); st.discovery.forget(p) })
}

@Composable
private fun DeviceCard(p: PeerInfo, trusted: Boolean, status: String, error: String, busy: Boolean, onClick: () -> Unit, onForget: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Card(
        Modifier.fillMaxWidth().clickable(onClick = onClick),
        shape = RoundedCornerShape(16.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
    ) {
        Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
            Surface(shape = RoundedCornerShape(12.dp), color = MaterialTheme.colorScheme.primaryContainer) {
                Icon(platformIcon(p.platform), null, Modifier.padding(10.dp).size(28.dp), tint = MaterialTheme.colorScheme.onPrimaryContainer)
            }
            Spacer(Modifier.width(16.dp))
            Column(Modifier.weight(1f)) {
                Text(p.name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Spacer(Modifier.height(4.dp))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (status.isNotEmpty()) { LinkChip(status); Spacer(Modifier.width(8.dp)) }
                    Text("${p.platformLabel} · ${p.address}", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                    if (trusted) {
                        Spacer(Modifier.width(6.dp))
                        Icon(Icons.Outlined.VerifiedUser, "Trusted", Modifier.size(14.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                if (error.isNotEmpty()) Text(error, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error, maxLines = 2)
            }
            if (busy) CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
            Box {
                IconButton({ menu = true }) { Icon(Icons.Outlined.MoreVert, "More") }
                DropdownMenu(menu, { menu = false }) {
                    DropdownMenuItem({ Text(if (trusted) "Forget (ask for PIN next time)" else "Remove") }, { menu = false; onForget() })
                }
            }
        }
    }
}

/** A large tappable tile: an icon over a one-line label, so text never squeezes the shape. */
@Composable
private fun ActionTile(label: String, icon: ImageVector, modifier: Modifier, container: Color, content: Color, onClick: () -> Unit) {
    Surface(onClick = onClick, shape = RoundedCornerShape(16.dp), color = container, modifier = modifier.heightIn(min = 84.dp)) {
        Column(Modifier.padding(12.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
            Icon(icon, null, Modifier.size(26.dp), tint = content)
            Spacer(Modifier.height(6.dp))
            Text(label, style = MaterialTheme.typography.labelLarge, color = content, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}
