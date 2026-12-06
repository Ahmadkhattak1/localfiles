package app.localfiles.core

import java.io.File
import java.nio.file.Files
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ServerTest {
    lateinit var tmp: File
    lateinit var shared: File
    lateinit var server: FileServer
    lateinit var peer: PeerInfo
    class Host : ServerHost {
        var clip = "hello clip"
        override fun readClipboard() = clip
        override fun writeClipboard(text: String): Boolean { clip = text; return true }
        override fun thumbnail(file: File, size: Int) = if (file.name.endsWith(".jpg")) byteArrayOf(1, 2, 3) else null
    }
    val host = Host()

    @BeforeTest fun setUp() {
        tmp = Files.createTempDirectory("lf").toFile()
        shared = File(tmp, "shared").apply { mkdirs() }
        File(shared, "hello.txt").writeText("hello world")
        File(shared, "sub/deeper").mkdirs()
        File(shared, "sub/deeper/Report.PDF").writeText("pdf")
        File(shared, "sub/pic.jpg").writeText("jpg")
        File(shared, ".hidden").mkdirs()
        File(shared, ".hidden/report-secret.txt").writeText("x")
        File(tmp, "outside.txt").writeText("secret")
        val ro = File(tmp, "ro").apply { mkdirs() }
        File(ro, "a.txt").writeText("a")
        val id = Identity.loadOrCreate(File(tmp, "identity.json"))
        server = FileServer(id, "Test Server", "linux", "1234",
            listOf(SharedRoot("r1", "Shared", shared), SharedRoot("r2", "ReadOnly", ro, readOnly = true)),
            host, File(tmp, "temp"))
        val port = server.start(0)
        peer = PeerInfo(id.deviceId, "Test Server", "linux", "127.0.0.1", port)
    }

    @AfterTest fun tearDown() { server.stop(); tmp.deleteRecursively() }

    fun client(pinned: String? = null) = PeerClient(peer, "client-1", "Test Client", pinned)

    fun signedIn() = client().also { it.info(); it.login("1234", false) }

    @Test fun identityPersistsAndCertificateIsValid() {
        val f = File(tmp, "identity.json")
        val a = Identity.loadOrCreate(f)
        val b = Identity.loadOrCreate(f)
        assertEquals(a.fingerprint, b.fingerprint)
        assertEquals(64, a.fingerprint.length)
        a.certificate.checkValidity()
        a.certificate.verify(a.certificate.publicKey)
        assertTrue(a.certificate.subjectX500Principal.name.contains("CN=${a.deviceId}"))
        assertTrue(a.certificate.subjectX500Principal.name.contains("O=LocalFiles"))
        assertEquals(3, a.certificate.version)
    }

    @Test fun infoOverTls() {
        val c = client()
        val info = c.info()
        assertEquals("Test Server", info.name)
        assertEquals(server.identity.fingerprint, c.seenFingerprint)
        assertEquals(server.identity.fingerprint, info.fingerprint)
        val probed = PeerClient.probe("127.0.0.1", peer.port)
        assertNotNull(probed)
        assertEquals(server.identity.fingerprint, probed.fingerprint)
    }

    @Test fun pinAuth() {
        val c = client()
        c.info()
        assertEquals(401, assertFailsWith<PeerException> { c.roots() }.status)
        assertEquals(401, assertFailsWith<PeerException> { c.login("0000", false) }.status)
        assertNull(c.login("1234", false))
        val roots = c.roots()
        assertEquals(setOf("client-1"), server.connectedClientIds)
        assertEquals(listOf("r1", "r2"), roots.roots.map { it.id })
        assertTrue(roots.roots[1].readOnly)
        server.pin = "9999"
        assertEquals(401, assertFailsWith<PeerException> { c.roots() }.status)
    }

    @Test fun lockoutAfterFiveWrongPins() {
        val c = client(); c.info()
        repeat(5) { assertEquals(401, assertFailsWith<PeerException> { c.login("0000", false) }.status) }
        assertEquals(429, assertFailsWith<PeerException> { c.login("1234", false) }.status)
    }

    @Test fun trustedDevices() {
        val c = client(); c.info()
        val key = c.login("1234", true)
        assertNotNull(key)
        assertEquals(1, server.trusted.size)
        server.pin = "5555" // trusted devices survive a PIN change
        val c2 = client(server.identity.fingerprint)
        c2.loginDevice(key)
        c2.roots()
        assertEquals(401, assertFailsWith<PeerException> { client().also { it.info() }.loginDevice("00".repeat(32)) }.status)
        server.removeTrusted("client-1")
        assertEquals(401, assertFailsWith<PeerException> { c2.roots() }.status)
        assertEquals(401, assertFailsWith<PeerException> { c2.loginDevice(key) }.status)
    }

    @Test fun pinnedFingerprintMismatchIsRefused() {
        val c = client("ab".repeat(32))
        assertFailsWith<IdentityChangedException> { c.info() }
    }

    @Test fun listSearchManifest() {
        val c = signedIn()
        val names = c.list("r1", "").map { it.name }.toSet()
        assertEquals(setOf("hello.txt", "sub", ".hidden"), names)
        val sub = c.list("r1", "sub")
        assertEquals(setOf("sub/deeper", "sub/pic.jpg"), sub.map { it.path }.toSet())
        val (results, truncated) = c.search("r1", "", "report")
        assertEquals(listOf("sub/deeper/Report.PDF"), results.map { it.path })
        assertTrue(!truncated)
        val (m, mt) = c.manifest("r1", "")
        assertEquals(setOf("hello.txt", "sub", "sub/deeper", "sub/deeper/Report.PDF", "sub/pic.jpg"), m.map { it.path }.toSet())
        assertTrue(!mt)
    }

    @Test fun pathSafety() {
        val c = signedIn()
        assertEquals(400, assertFailsWith<PeerException> { c.list("r1", "../") }.status)
        assertEquals(400, assertFailsWith<PeerException> { c.list("r1", "sub/../..") }.status)
        Files.createSymbolicLink(File(shared, "escape").toPath(), tmp.toPath())
        assertEquals(403, assertFailsWith<PeerException> { c.list("r1", "escape") }.status)
        assertEquals(404, assertFailsWith<PeerException> { c.list("nope", "") }.status)
    }

    @Test fun downloadWithRangeAndResume() {
        val big = File(shared, "big.bin")
        val bytes = ByteArray(3_000_000) { (it * 31 % 251).toByte() }
        big.writeBytes(bytes)
        val c = signedIn()
        val dest = File(tmp, "dl/big.bin")
        c.download("r1", "big.bin", dest)
        assertTrue(bytes.contentEquals(dest.readBytes()))

        // Range + ETag headers
        val conn = c.open("GET", "/api/file" + PeerClient.qs("root" to "r1", "path" to "big.bin"))
        conn.setRequestProperty("Range", "bytes=10-19")
        assertEquals(206, conn.responseCode)
        assertEquals("bytes 10-19/3000000", conn.getHeaderField("Content-Range"))
        assertTrue(bytes.copyOfRange(10, 20).contentEquals(conn.inputStream.readBytes()))
        val etag = conn.getHeaderField("ETag")
        assertEquals("\"3000000-${big.lastModified()}\"", etag)

        val stale = c.open("GET", "/api/file" + PeerClient.qs("root" to "r1", "path" to "big.bin"))
        stale.setRequestProperty("Range", "bytes=10-")
        stale.setRequestProperty("If-Range", "\"1-1\"")
        assertEquals(200, stale.responseCode)
        stale.inputStream.close()

        val bad = c.open("GET", "/api/file" + PeerClient.qs("root" to "r1", "path" to "big.bin"))
        bad.setRequestProperty("Range", "bytes=5000000-")
        assertEquals(416, bad.responseCode)

        val head = c.open("HEAD", "/api/file" + PeerClient.qs("root" to "r1", "path" to "big.bin"))
        assertEquals(200, head.responseCode)
        assertEquals("3000000", head.getHeaderField("Content-Length"))
    }

    @Test fun smallUploadNeverOverwrites() {
        val c = signedIn()
        val data = "new content".toByteArray()
        val n1 = c.upload("r1", "", "hello.txt", data.size.toLong(), { data.inputStream().apply { skip(it) } })
        assertEquals("hello (1).txt", n1)
        assertEquals("hello world", File(shared, "hello.txt").readText())
        assertEquals("new content", File(shared, "hello (1).txt").readText())
        assertEquals(403, assertFailsWith<PeerException> { c.upload("r2", "", "x.txt", 1, { "x".byteInputStream() }) }.status)
        assertTrue(File(tmp, "temp").listFiles().orEmpty().isEmpty())
    }

    @Test fun resumableUpload() {
        val c = signedIn()
        val size = 20L * 1024 * 1024 + 123
        val data = ByteArray(size.toInt()) { (it % 253).toByte() }
        val mtime = 1_600_000_000_000L
        val name = c.upload("r1", "sub", "big.bin", size, { off -> data.inputStream().apply { skip(off) } }, mtime = mtime, overwrite = true)
        assertEquals("big.bin", name)
        val f = File(shared, "sub/big.bin")
        assertTrue(data.contentEquals(f.readBytes()))
        assertEquals(mtime, f.lastModified())

        // Wrong offset → 409 with the server's offset; status reports progress.
        val id = c.call("POST", "/api/upload/start", mapOf("root" to "r1", "path" to "", "name" to "x.bin", "size" to 10)).str("id")
        val e = assertFailsWith<PeerException> { c.call("PUT", "/api/upload/chunk" + PeerClient.qs("id" to id, "offset" to "5")) }
        assertEquals(409, e.status)
        assertEquals(0L, e.body.long("offset"))
        assertEquals(10L, c.call("GET", "/api/upload/status" + PeerClient.qs("id" to id)).long("size"))
        assertEquals(404, assertFailsWith<PeerException> { c.call("GET", "/api/upload/status?id=nope") }.status)
        // overwrite=true replaces
        val n2 = c.upload("r1", "sub", "big.bin", 3, { "abc".byteInputStream() }, mtime = mtime, overwrite = true)
        assertEquals("big.bin", n2)
        assertEquals("abc", f.readText())
    }

    @Test fun mkdirDeleteThumbClipboard() {
        val c = signedIn()
        assertEquals("sub/new", c.mkdir("r1", "sub", "new"))
        assertEquals(409, assertFailsWith<PeerException> { c.mkdir("r1", "sub", "new") }.status)
        c.delete("r1", "sub/new")
        assertTrue(!File(shared, "sub/new").exists())
        assertEquals(400, assertFailsWith<PeerException> { c.delete("r1", "") }.status)
        assertEquals(403, assertFailsWith<PeerException> { c.delete("r2", "a.txt") }.status)
        assertTrue(byteArrayOf(1, 2, 3).contentEquals(c.thumb("r1", "sub/pic.jpg", 256)))
        assertNull(c.thumb("r1", "hello.txt", 256))
        assertEquals(403, assertFailsWith<PeerException> { c.clipboard() }.status)
        server.clipboardEnabled = true
        assertTrue(c.roots().clipboard)
        assertEquals("hello clip", c.clipboard())
        c.setClipboard("from client ✓")
        assertEquals("from client ✓", host.clip)
    }

    @Test fun jsonRoundTrip() {
        val v = mapOf("a" to "x\"y\\z\n✓", "b" to listOf(1L, 2.5, true, null), "c" to mapOf<String, Any?>())
        assertEquals(v, Json.parse(Json.write(v)))
        assertEquals("é", Json.parse("\"\\u00e9\""))
    }
}
