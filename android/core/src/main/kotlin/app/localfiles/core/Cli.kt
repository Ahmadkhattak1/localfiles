package app.localfiles.core

import java.io.File

/**
 * Headless LocalFiles v2 server and client for testing (runs anywhere with a JVM):
 *   serve <folder> <pin> [port] [name]   shares a folder
 *   ls <host:port> <pin> [path]          signs in and lists the first shared folder
 */
fun main(args: Array<String>) {
    when (args.firstOrNull()) {
        "serve" -> {
            val folder = File(args.getOrNull(1) ?: return usage())
            val pin = args.getOrNull(2) ?: return usage()
            val port = args.getOrNull(3)?.toIntOrNull() ?: Protocol.DEFAULT_PORT
            val name = args.getOrNull(4) ?: "LocalFiles CLI"
            val id = Identity.loadOrCreate(File(System.getProperty("user.home"), ".localfiles-cli/identity.json"))
            val server = FileServer(id, name, "linux", pin, listOf(SharedRoot("files", folder.name.ifEmpty { "Files" }, folder.absoluteFile)),
                object : ServerHost {
                    var clip = ""
                    override fun readClipboard() = clip
                    override fun writeClipboard(text: String): Boolean { clip = text; return true }
                    override fun activity(message: String) = println(message)
                }, File(System.getProperty("java.io.tmpdir"), "localfiles-cli-uploads"))
            server.clipboardEnabled = true
            val p = server.start(port)
            println("Serving ${folder.absolutePath} on port $p, PIN $pin, fingerprint ${id.fingerprint}")
            Thread.currentThread().join()
        }
        "ls" -> {
            val (host, port) = (args.getOrNull(1) ?: return usage()).split(':').let { it[0] to (it.getOrNull(1)?.toIntOrNull() ?: Protocol.DEFAULT_PORT) }
            val info = PeerClient.probe(host, port, 4000) ?: error("No LocalFiles v2 device at $host:$port")
            val c = PeerClient(info, "cli", "LocalFiles CLI")
            c.info()
            c.login(args.getOrNull(2) ?: return usage(), false)
            val root = c.roots().roots.first()
            println("${info.name} (${info.platform}) › ${root.name}")
            for (e in c.list(root.id, args.getOrNull(3) ?: "")) println((if (e.dir) "d " else "  ") + e.name + if (e.dir) "" else "  ${Format.bytes(e.size)}")
        }
        else -> usage()
    }
}

private fun usage() {
    println("usage: serve <folder> <pin> [port] [name] | ls <host:port> <pin> [path]")
}
