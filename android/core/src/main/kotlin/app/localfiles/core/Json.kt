package app.localfiles.core

/**
 * A tiny JSON reader/writer, so the core has no dependencies and runs on both the JVM and Android.
 * Objects become Map<String, Any?>, arrays List<Any?>, numbers Long or Double.
 */
object Json {
    fun parse(text: String): Any? = Parser(text).run { val v = value(); ws(); if (i != s.length) err(); v }

    @Suppress("UNCHECKED_CAST")
    fun obj(text: String): Map<String, Any?> = parse(text) as? Map<String, Any?> ?: throw IllegalArgumentException("Expected a JSON object")

    fun write(v: Any?): String = StringBuilder().also { write(it, v) }.toString()

    private fun write(sb: StringBuilder, v: Any?) {
        when (v) {
            null -> sb.append("null")
            is String -> str(sb, v)
            is Boolean -> sb.append(v)
            is Int, is Long, is Short, is Byte -> sb.append(v)
            is Number -> { val d = v.toDouble(); if (d.isFinite()) sb.append(d) else sb.append("null") }
            is Map<*, *> -> {
                sb.append('{'); var first = true
                for ((k, value) in v) { if (!first) sb.append(','); first = false; str(sb, k.toString()); sb.append(':'); write(sb, value) }
                sb.append('}')
            }
            is Iterable<*> -> {
                sb.append('['); var first = true
                for (x in v) { if (!first) sb.append(','); first = false; write(sb, x) }
                sb.append(']')
            }
            is Array<*> -> write(sb, v.asList())
            else -> str(sb, v.toString())
        }
    }

    private fun str(sb: StringBuilder, s: String) {
        sb.append('"')
        for (c in s) when {
            c == '"' -> sb.append("\\\"")
            c == '\\' -> sb.append("\\\\")
            c == '\n' -> sb.append("\\n")
            c == '\r' -> sb.append("\\r")
            c == '\t' -> sb.append("\\t")
            c < ' ' || c == ' ' || c == ' ' -> sb.append(String.format("\\u%04x", c.code))
            else -> sb.append(c)
        }
        sb.append('"')
    }

    private class Parser(val s: String) {
        var i = 0
        fun err(): Nothing = throw IllegalArgumentException("Bad JSON at $i")
        fun ws() { while (i < s.length && s[i].isWhitespace()) i++ }
        fun value(): Any? {
            ws()
            if (i >= s.length) err()
            return when (s[i]) {
                '{' -> {
                    i++; val m = LinkedHashMap<String, Any?>(); ws()
                    if (s.getOrNull(i) == '}') { i++; return m }
                    while (true) {
                        ws(); if (s.getOrNull(i) != '"') err()
                        val k = string(); ws(); if (s.getOrNull(i) != ':') err(); i++
                        m[k] = value(); ws()
                        when (s.getOrNull(i)) { ',' -> i++; '}' -> { i++; return m }; else -> err() }
                    }
                    @Suppress("UNREACHABLE_CODE") m
                }
                '[' -> {
                    i++; val l = ArrayList<Any?>(); ws()
                    if (s.getOrNull(i) == ']') { i++; return l }
                    while (true) {
                        l.add(value()); ws()
                        when (s.getOrNull(i)) { ',' -> i++; ']' -> { i++; return l }; else -> err() }
                    }
                    @Suppress("UNREACHABLE_CODE") l
                }
                '"' -> string()
                't' -> lit("true", true)
                'f' -> lit("false", false)
                'n' -> lit("null", null)
                else -> number()
            }
        }
        fun lit(w: String, v: Any?): Any? { if (!s.startsWith(w, i)) err(); i += w.length; return v }
        fun number(): Any {
            val start = i
            if (s.getOrNull(i) == '-') i++
            while (i < s.length && (s[i].isDigit() || s[i] in ".eE+-")) i++
            val t = s.substring(start, i)
            if (t.isEmpty() || t == "-") err()
            return t.toLongOrNull() ?: t.toDoubleOrNull() ?: err()
        }
        fun string(): String {
            i++; val sb = StringBuilder()
            while (true) {
                if (i >= s.length) err()
                val c = s[i++]
                when (c) {
                    '"' -> return sb.toString()
                    '\\' -> {
                        if (i >= s.length) err()
                        when (val e = s[i++]) {
                            '"' -> sb.append('"'); '\\' -> sb.append('\\'); '/' -> sb.append('/')
                            'b' -> sb.append('\b'); 'f' -> sb.append('\u000C'); 'n' -> sb.append('\n')
                            'r' -> sb.append('\r'); 't' -> sb.append('\t')
                            'u' -> { if (i + 4 > s.length) err(); sb.append(s.substring(i, i + 4).toInt(16).toChar()); i += 4 }
                            else -> { sb.append(e) }
                        }
                    }
                    else -> sb.append(c)
                }
            }
        }
    }
}

// Typed accessors for parsed JSON objects.
fun Map<String, Any?>.str(k: String): String = this[k] as? String ?: ""
fun Map<String, Any?>.strOrNull(k: String): String? = this[k] as? String
fun Map<String, Any?>.long(k: String): Long = (this[k] as? Number)?.toLong() ?: 0L
fun Map<String, Any?>.longOrNull(k: String): Long? = (this[k] as? Number)?.toLong()
fun Map<String, Any?>.bool(k: String): Boolean = this[k] as? Boolean ?: false
@Suppress("UNCHECKED_CAST")
fun Map<String, Any?>.objs(k: String): List<Map<String, Any?>> = (this[k] as? List<*>)?.filterIsInstance<Map<String, Any?>>() ?: emptyList()
