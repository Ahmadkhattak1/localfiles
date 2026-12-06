package app.localfiles.core

import java.io.ByteArrayOutputStream
import java.io.File
import java.math.BigInteger
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.text.SimpleDateFormat
import java.util.Base64
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext

/**
 * This install's device id and TLS certificate (protocol v2, section 1): a self-signed ECDSA P-256
 * certificate with CN=<device id>, O=LocalFiles, kept forever. Its SHA-256 fingerprint identifies the device.
 */
class Identity(val deviceId: String, val privateKey: PrivateKey, val certificate: X509Certificate) {
    val fingerprint: String = fingerprintOf(certificate)

    /** An SSLContext that serves this device's certificate. */
    fun serverContext(): SSLContext {
        val ks = KeyStore.getInstance(KeyStore.getDefaultType()).apply { load(null, null) }
        val pw = "localfiles".toCharArray()
        ks.setKeyEntry("device", privateKey, pw, arrayOf(certificate))
        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(ks, pw) }
        return SSLContext.getInstance("TLS").apply { init(kmf.keyManagers, null, SecureRandom()) }
    }

    companion object {
        fun fingerprintOf(cert: java.security.cert.Certificate): String =
            MessageDigest.getInstance("SHA-256").digest(cert.encoded).hex()

        /** Loads the identity stored in [file], or creates and stores a new one. */
        fun loadOrCreate(file: File, newDeviceId: () -> String = { UUID.randomUUID().toString() }): Identity {
            if (file.exists()) {
                runCatching {
                    val m = Json.obj(file.readText())
                    val key = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(Base64.getDecoder().decode(m.str("key"))))
                    val cert = CertificateFactory.getInstance("X.509")
                        .generateCertificate(Base64.getDecoder().decode(m.str("cert")).inputStream()) as X509Certificate
                    return Identity(m.str("id"), key, cert)
                }
            }
            val id = create(newDeviceId())
            file.parentFile?.mkdirs()
            val tmp = File(file.path + ".tmp")
            tmp.writeText(Json.write(mapOf(
                "id" to id.deviceId,
                "key" to Base64.getEncoder().encodeToString(id.privateKey.encoded),
                "cert" to Base64.getEncoder().encodeToString(id.certificate.encoded),
            )))
            tmp.renameTo(file)
            return id
        }

        fun create(deviceId: String): Identity {
            val kpg = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1"), SecureRandom()) }
            val kp = kpg.generateKeyPair()
            val now = System.currentTimeMillis()
            val day = 86_400_000L
            val serial = ByteArray(16).also { SecureRandom().nextBytes(it) }.also { it[0] = (it[0].toInt() and 0x7f or 0x01).toByte() }
            val name = seq(
                set(seq(oid("2.5.4.3"), tlv(0x0c, deviceId.toByteArray()))),
                set(seq(oid("2.5.4.10"), tlv(0x0c, "LocalFiles".toByteArray()))),
            )
            val alg = seq(oid("1.2.840.10045.4.3.2"))
            val tbs = seq(
                tlv(0xa0, int(BigInteger.valueOf(2))),
                int(BigInteger(1, serial)),
                alg,
                name,
                seq(time(now - day), time(now + 20 * 365L * day + 5 * day)),
                name,
                kp.public.encoded,
            )
            val sig = Signature.getInstance("SHA256withECDSA").run { initSign(kp.private); update(tbs); sign() }
            val der = seq(tbs, alg, tlv(0x03, byteArrayOf(0) + sig))
            val cert = CertificateFactory.getInstance("X.509").generateCertificate(der.inputStream()) as X509Certificate
            return Identity(deviceId, kp.private, cert)
        }

        // ---- minimal DER encoding --------------------------------------------------------------

        private fun tlv(tag: Int, content: ByteArray): ByteArray {
            val out = ByteArrayOutputStream()
            out.write(tag)
            val n = content.size
            when {
                n < 0x80 -> out.write(n)
                n < 0x100 -> { out.write(0x81); out.write(n) }
                n < 0x10000 -> { out.write(0x82); out.write(n shr 8); out.write(n and 0xff) }
                else -> { out.write(0x83); out.write(n shr 16); out.write((n shr 8) and 0xff); out.write(n and 0xff) }
            }
            out.write(content)
            return out.toByteArray()
        }

        private fun seq(vararg parts: ByteArray) = tlv(0x30, parts.fold(ByteArray(0)) { a, b -> a + b })
        private fun set(vararg parts: ByteArray) = tlv(0x31, parts.fold(ByteArray(0)) { a, b -> a + b })
        private fun int(v: BigInteger) = tlv(0x02, v.toByteArray())

        private fun oid(dotted: String): ByteArray {
            val p = dotted.split('.').map { it.toLong() }
            val out = ByteArrayOutputStream()
            out.write((p[0] * 40 + p[1]).toInt())
            for (v in p.drop(2)) {
                val bytes = ArrayList<Int>()
                var x = v
                bytes.add((x and 0x7f).toInt()); x = x shr 7
                while (x > 0) { bytes.add(((x and 0x7f) or 0x80).toInt()); x = x shr 7 }
                bytes.reversed().forEach { out.write(it) }
            }
            return tlv(0x06, out.toByteArray())
        }

        private fun time(ms: Long): ByteArray {
            val utc = TimeZone.getTimeZone("UTC")
            val year = java.util.Calendar.getInstance(utc).apply { timeInMillis = ms }.get(java.util.Calendar.YEAR)
            return if (year < 2050) {
                tlv(0x17, SimpleDateFormat("yyMMddHHmmss'Z'", Locale.US).apply { timeZone = utc }.format(Date(ms)).toByteArray())
            } else {
                tlv(0x18, SimpleDateFormat("yyyyMMddHHmmss'Z'", Locale.US).apply { timeZone = utc }.format(Date(ms)).toByteArray())
            }
        }
    }
}

fun ByteArray.hex(): String {
    val d = "0123456789abcdef"
    val sb = StringBuilder(size * 2)
    for (b in this) { sb.append(d[(b.toInt() shr 4) and 0xf]); sb.append(d[b.toInt() and 0xf]) }
    return sb.toString()
}

fun String.unhex(): ByteArray = ByteArray(length / 2) { substring(it * 2, it * 2 + 2).toInt(16).toByte() }
