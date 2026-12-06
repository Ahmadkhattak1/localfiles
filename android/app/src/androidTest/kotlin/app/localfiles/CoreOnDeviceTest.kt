package app.localfiles

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.localfiles.core.FileServer
import app.localfiles.core.Identity
import app.localfiles.core.PeerClient
import app.localfiles.core.PeerInfo
import app.localfiles.core.SharedRoot
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/** Runs the protocol code on Android's own TLS stack (Conscrypt), as server and as client. */
@RunWith(AndroidJUnit4::class)
class CoreOnDeviceTest {
    private val ctx = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun serverAndClientOnDevice() {
        val dir = File(ctx.filesDir, "test-share").apply { deleteRecursively(); mkdirs() }
        val bmp = Bitmap.createBitmap(640, 480, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.rgb(30, 120, 220)) }
        File(dir, "photo.jpg").outputStream().use { bmp.compress(Bitmap.CompressFormat.JPEG, 90, it) }
        File(dir, "notes.txt").writeText("hello from android")
        val id = Identity.loadOrCreate(File(ctx.filesDir, "test-identity.json"))
        val server = FileServer(id, "Test phone", "android", "2468", listOf(SharedRoot("r", "Share", dir)),
            object : app.localfiles.core.ServerHost {
                // Android thumbnails, without saving this test's trusted device into the app's settings.
                val real = AndroidHost(LocalFilesApp.state)
                override fun thumbnail(file: File, size: Int) = real.thumbnail(file, size)
            }, File(ctx.cacheDir, "test-up"))
        val port = server.start(0)
        try {
            val info = PeerClient.probe("127.0.0.1", port)
            assertNotNull(info)
            assertEquals(id.fingerprint, info!!.fingerprint)
            val c = PeerClient(info, "dev-client", "Device client")
            c.info()
            val key = c.login("2468", remember = true)
            assertNotNull(key)
            val names = c.list("r", "").map { it.name }.toSet()
            assertEquals(setOf("photo.jpg", "notes.txt"), names)
            val thumb = c.thumb("r", "photo.jpg", 128)
            assertNotNull("Android should make a JPEG thumbnail", thumb)
            val t = BitmapFactory.decodeByteArray(thumb, 0, thumb!!.size)
            assertTrue(t.width <= 128 && t.height <= 128)
            val data = ByteArray(12 * 1024 * 1024) { (it % 17).toByte() }
            c.upload("r", "", "big.bin", data.size.toLong(), { off -> data.inputStream().apply { skip(off) } }, mtime = 1_600_000_000_000, overwrite = true)
            assertArrayEquals(data, File(dir, "big.bin").readBytes())
            val back = c.download("r", "big.bin", File(ctx.cacheDir, "back.bin"))
            assertArrayEquals(data, back.readBytes())
            val c2 = PeerClient(info, "dev-client", "Device client", c.seenFingerprint)
            c2.loginDevice(key!!)
            assertEquals(1, c2.roots().roots.size)
        } finally {
            server.stop()
        }
    }

    /** The Kotlin client on Android against the desktop server CI runs on the host (10.0.2.2). */
    @Test fun clientAgainstHostServer() {
        val host = Screens.arg("lfHost", "")
        if (host.isEmpty()) return
        val port = Screens.arg("lfPort", "47999").toInt()
        val info = PeerClient.probe(host, port, 5000)
        assertNotNull("No LocalFiles server at $host:$port", info)
        val c = PeerClient(info!!, "emulator", "Emulator")
        c.info()
        c.login(Screens.arg("lfPin", "4321"), false)
        val root = c.roots().roots.first()
        assertTrue(c.list(root.id, "").any { it.name == "hello.txt" })
        val f = c.download(root.id, "hello.txt", File(ctx.cacheDir, "hello.txt"))
        assertEquals("hello from the desktop\n", f.readText())
    }
}
