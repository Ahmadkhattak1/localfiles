package app.localfiles.ui

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Devices
import androidx.compose.material.icons.outlined.PhoneAndroid
import androidx.compose.material.icons.outlined.SwapVert
import androidx.compose.material.icons.outlined.Sync
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.ui.Modifier
import app.localfiles.LocalFilesApp
import app.localfiles.core.PeerClient
import app.localfiles.core.PeerInfo
import app.localfiles.core.RemoteEntry

sealed interface Route {
    data class Home(val tab: Int) : Route
    class Browse(val model: BrowserModel) : Route
    class Preview(val model: BrowserModel, val entry: RemoteEntry) : Route
}

/** A tiny back stack: Home tabs, a device's files, a preview. */
object Nav {
    val stack = mutableStateListOf<Route>(Route.Home(0))
    val top: Route get() = stack.last()
    fun push(r: Route) { stack.add(r) }
    fun pop(): Boolean { if (stack.size <= 1) return false; stack.removeAt(stack.lastIndex); return true }
    fun home(tab: Int) { stack.clear(); stack.add(Route.Home(tab)) }
    fun browse(peer: PeerInfo, client: PeerClient) { push(Route.Browse(BrowserModel(LocalFilesApp.state, peer, client))) }
}

class MainActivity : ComponentActivity() {
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        handleShare(intent)
        if (Build.VERSION.SDK_INT >= 33) notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        setContent { LocalFilesTheme { AppRoot() } }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleShare(intent)
    }

    override fun onResume() {
        super.onResume()
        LocalFilesApp.state.discovery.start()
    }

    companion object {
        /** Opens a tab of the home screen (from a notification). */
        const val EXTRA_TAB = "tab"
    }

    /** "Share › LocalFiles" from another app: remember the files and let the user pick a device and folder. */
    private fun handleShare(intent: Intent?) {
        intent ?: return
        if (intent.hasExtra(EXTRA_TAB)) { Nav.home(intent.getIntExtra(EXTRA_TAB, 0)); intent.removeExtra(EXTRA_TAB); return }
        val uris: List<Uri> = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(
                if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else @Suppress("DEPRECATION") intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            Intent.ACTION_SEND_MULTIPLE ->
                (if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else @Suppress("DEPRECATION") intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)).orEmpty()
            else -> return
        }
        if (uris.isEmpty()) return
        // "Share › LocalFiles": add to this phone's shared files, which every device can open.
        LocalFilesApp.state.addToShared(uris)
        Nav.home(3)
    }
}

@Composable
fun AppRoot() {
    when (val r = Nav.top) {
        is Route.Home -> HomeScreen(r.tab)
        is Route.Browse -> {
            BackHandler { if (!r.model.back()) Nav.pop() }
            BrowserScreen(r.model)
        }
        is Route.Preview -> {
            BackHandler { Nav.pop() }
            PreviewScreen(r.model, r.entry)
        }
    }
}

@Composable
fun HomeScreen(tab: Int) {
    val st = LocalFilesApp.state
    BackHandler(enabled = tab != 0 || Nav.stack.size > 1) { if (!Nav.pop()) Nav.home(0) }
    Scaffold(
        bottomBar = {
            NavigationBar {
                NavigationBarItem(tab == 0, { Nav.home(0) }, { Icon(Icons.Outlined.Devices, null) }, label = { Text("Devices") })
                NavigationBarItem(tab == 1, { Nav.home(1) }, {
                    BadgedBox(badge = { if (st.transfers.active > 0) Badge { Text("${st.transfers.active}") } }) {
                        Icon(Icons.Outlined.SwapVert, null)
                    }
                }, label = { Text("Transfers") })
                NavigationBarItem(tab == 2, { Nav.home(2) }, { Icon(Icons.Outlined.Sync, null) }, label = { Text("Sync") })
                NavigationBarItem(tab == 3, { Nav.home(3) }, { Icon(Icons.Outlined.PhoneAndroid, null) }, label = { Text("This phone") })
            }
        },
    ) { pad ->
        val m = Modifier.padding(bottom = pad.calculateBottomPadding())
        when (tab) {
            0 -> DevicesScreen(m)
            1 -> TransfersScreen(m)
            2 -> SyncScreen(m)
            else -> ShareScreen(m)
        }
    }
}
