package app.localfiles

import android.Manifest
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isEnabled
import androidx.compose.ui.test.performTextClearance
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performTextInput
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.rule.GrantPermissionRule
import app.localfiles.ui.MainActivity
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Drives the real app like a person would: add the desktop server by address, sign in with the PIN,
 * browse, search, preview, download, then turn on sharing. Takes screenshots along the way.
 */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class UiFlowTest {
    @get:Rule(order = 0) val perms: GrantPermissionRule = GrantPermissionRule.grant(Manifest.permission.POST_NOTIFICATIONS)
    @get:Rule(order = 1) val ui = createAndroidComposeRule<MainActivity>()

    /** Types into the dialog's field once its focus has settled, and checks the button became enabled. */
    private fun typeInto(text: String, button: String) {
        Thread.sleep(600)
        repeat(4) {
            // The field can be recreated while the dialog settles; try again rather than fail on a stale node.
            runCatching {
                ui.onNode(hasSetTextAction()).performTextClearance()
                ui.onNode(hasSetTextAction()).performTextInput(text)
            }
            ui.waitForIdle()
            if (ui.onAllNodes(hasText(button) and isEnabled()).fetchSemanticsNodes().isNotEmpty()) return
            Thread.sleep(500)
        }
    }

    @Test fun connectBrowseDownloadShare() {
        val host = Screens.arg("lfHost", "")
        if (host.isEmpty()) return
        val port = Screens.arg("lfPort", "47999")
        val pin = Screens.arg("lfPin", "4321")
        Screens.shell("appops set app.localfiles MANAGE_EXTERNAL_STORAGE allow")

        ui.waitUntilAtLeastOneExists(hasText("Looking for devices…"), 10_000)
        Screens.shot("01-devices-empty")

        ui.onNodeWithContentDescription("Add by address").performClick()
        ui.waitUntilAtLeastOneExists(hasText("Add a device"), 10_000)
        typeInto("$host:$port", "Add")
        ui.onNodeWithText("Add").performClick()
        ui.waitUntilAtLeastOneExists(hasText("LocalFiles CLI"), 20_000)
        Screens.shot("02-devices")

        Thread.sleep(1000) // let the keyboard from the Add dialog finish closing
        for (attempt in 1..4) {
            ui.waitForIdle()
            runCatching { ui.onNodeWithText("LocalFiles CLI").performClick() }
            // Signing in first tries without a PIN over TLS, which can be slow on the emulator.
            val shown = runCatching { ui.waitUntilAtLeastOneExists(hasText("Connect to LocalFiles CLI"), 12_000) }.isSuccess
            if (shown) break
        }
        ui.waitUntilAtLeastOneExists(hasText("Connect to LocalFiles CLI"), 10_000)
        typeInto(pin, "Connect")
        Screens.shot("03-pin")
        ui.onNodeWithText("Connect").performClick()
        ui.waitUntilAtLeastOneExists(hasText("hello.txt"), 20_000)
        Screens.shot("04-browser")

        ui.onNodeWithText("Photos").performClick()
        ui.waitUntilAtLeastOneExists(hasText("sunset.jpg"), 10_000)
        Screens.shot("05-folder")
        ui.onNodeWithText("sunset.jpg").performClick()
        ui.waitUntilAtLeastOneExists(hasContentDescription("Photo preview"), 20_000)
        Screens.shot("06-preview")
        ui.onNodeWithContentDescription("Back").performClick()
        ui.waitUntilAtLeastOneExists(hasText("Shared"), 10_000)
        ui.onNodeWithText("Shared").performClick() // breadcrumb: back to the top folder
        ui.waitUntilAtLeastOneExists(hasText("hello.txt"), 10_000)

        ui.onNodeWithContentDescription("Search").performClick()
        Thread.sleep(600) // let the field take focus first
        ui.onNode(hasSetTextAction()).performTextInput("report")
        ui.onNode(hasSetTextAction()).performImeAction()
        ui.waitUntilAtLeastOneExists(hasText("Report.pdf"), 15_000)
        Screens.shot("07-search")
        ui.onNodeWithContentDescription("Close search").performClick()

        ui.waitUntilAtLeastOneExists(hasText("Photos"), 10_000)
        ui.onNodeWithContentDescription("Download hello.txt").performClick()
        ui.waitUntilAtLeastOneExists(hasText("Downloaded hello.txt"), 20_000)
        Screens.shot("08-transfer-bar")
        ui.onNodeWithText("View in Transfers").performClick()
        ui.waitUntilAtLeastOneExists(hasText("Saved in Downloads › LocalFiles"), 20_000)
        Screens.shot("08b-transfers")

        ui.onNodeWithText("This phone").performClick()
        ui.waitUntilAtLeastOneExists(hasText("Share this phone"), 10_000)
        LocalFilesApp.state.let { st -> ui.runOnUiThread { st.startSharing() } }
        ui.waitUntilAtLeastOneExists(hasText("PIN"), 10_000)
        Screens.shot("09-this-phone-sharing")
        ui.runOnUiThread { LocalFilesApp.state.stopSharing() }

        ui.onNodeWithText("Sync").performClick()
        Screens.shot("10-sync")
    }
}
