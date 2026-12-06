package app.localfiles.core

import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * Runs the Kotlin client against another implementation's server (CI starts the C# headless server).
 * Skipped unless LF_INTEROP_PORT is set. The server shares a folder holding hello.txt = "hello from windows\n".
 */
class InteropTest {
    @Test fun againstOtherServer() {
        val port = System.getenv("LF_INTEROP_PORT")?.toIntOrNull() ?: return println("LF_INTEROP_PORT not set: skipped")
        val pin = System.getenv("LF_INTEROP_PIN").orEmpty().ifEmpty { "4321" }
        val info = PeerClient.probe("127.0.0.1", port) ?: error("No LocalFiles v2 server on $port")
        val c = PeerClient(info, "kotlin-interop", "Kotlin interop")
        c.info()
        val key = c.login(pin, remember = true)
        val root = c.roots().roots.first()
        val entries = c.list(root.id, "")
        assertTrue(entries.any { it.name == "hello.txt" }, entries.toString())
        val tmp = Files.createTempDirectory("lfi").toFile()
        val f = c.download(root.id, "hello.txt", File(tmp, "hello.txt"))
        assertEquals("hello from windows\n", f.readText())
        val data = ByteArray(9 * 1024 * 1024) { (it % 7).toByte() }
        val name = c.upload(root.id, "", "from-kotlin.bin", data.size.toLong(), { data.inputStream().apply { skip(it) } }, mtime = 1_600_000_000_000, overwrite = true)
        assertEquals("from-kotlin.bin", name)
        val back = c.download(root.id, "from-kotlin.bin", File(tmp, "back.bin"))
        assertTrue(data.contentEquals(back.readBytes()))
        if (key != null) {
            val c2 = PeerClient(info, "kotlin-interop", "Kotlin interop", c.seenFingerprint)
            c2.loginDevice(key)
            c2.roots()
        }
        println("Interop OK against ${info.name} (${info.platform})")
    }
}
