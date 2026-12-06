package app.localfiles.core

import java.io.File
import java.nio.file.Files
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class SyncTest {
    lateinit var tmp: File
    lateinit var remote: File
    lateinit var local: File
    lateinit var server: FileServer
    lateinit var client: PeerClient

    @BeforeTest fun setUp() {
        tmp = Files.createTempDirectory("lfsync").toFile()
        remote = File(tmp, "remote/Docs").apply { mkdirs() }
        local = File(tmp, "local").apply { mkdirs() }
        val id = Identity.create("srv")
        server = FileServer(id, "Server", "linux", "1", listOf(SharedRoot("r", "R", File(tmp, "remote"))), object : ServerHost {}, File(tmp, "t"))
        val port = server.start(0)
        client = PeerClient(PeerInfo("srv", "Server", "linux", "127.0.0.1", port), "c", "C")
        client.info(); client.login("1", false)
    }

    @AfterTest fun tearDown() { server.stop(); tmp.deleteRecursively() }

    fun engine() = SyncEngine(client, local, "r", "Docs", File(tmp, "state.json"), "Server")
    fun tree(d: File) = d.walkTopDown().filter { it != d && !it.name.startsWith(".") }.map { it.relativeTo(d).path + if (it.isDirectory) "/" else "=" + it.readText() }.toSortedSet()

    @Test fun twoWaySync() {
        File(remote, "a.txt").writeText("remote a")
        File(remote, "dir/b.txt").apply { parentFile.mkdirs() }.writeText("remote b")
        File(local, "c.txt").writeText("local c")
        File(local, ".hidden").writeText("skip")
        var r = engine().run()
        assertEquals(tree(remote), tree(local), r.toString())
        assertTrue(!File(remote, ".hidden").exists())
        assertEquals("Up to date", engine().run().toString())

        // local edit → upload; remote edit → download
        Thread.sleep(2100)
        File(local, "c.txt").writeText("local c v2")
        File(remote, "a.txt").writeText("remote a v2")
        r = engine().run()
        assertEquals(1, r.uploaded, r.toString()); assertEquals(1, r.downloaded, r.toString())
        assertEquals(tree(remote), tree(local))

        // deletions propagate
        File(local, "c.txt").delete()
        File(remote, "dir").deleteRecursively()
        r = engine().run()
        assertEquals(tree(remote), tree(local), r.toString())
        assertTrue(!File(remote, "c.txt").exists() && !File(local, "dir").exists())

        // conflict keeps both
        Thread.sleep(2100)
        File(local, "a.txt").writeText("local edit")
        File(remote, "a.txt").writeText("remote edit!")
        r = engine().run()
        assertEquals(1, r.conflicts, r.toString())
        assertEquals("local edit", File(remote, "a.txt").readText())
        assertTrue(local.list()!!.any { it.startsWith("a (conflict Server ") })
        assertEquals(tree(remote), tree(local))
        assertEquals("Up to date", engine().run().toString())
    }

    @Test fun firstSyncNeverDeletes() {
        File(remote, "x.txt").writeText("x")
        File(local, "y.txt").writeText("y")
        engine().run()
        assertTrue(File(local, "x.txt").exists() && File(remote, "y.txt").exists())
    }
}
