package dev.devfrs.supabase_crashlytics

import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException

/**
 * The reports directory of docs/contract.md section 5. A report is written to `<id>.tmp` and renamed
 * to `<id>.json`, so a half-written file (the process died while writing) is never listed.
 */
internal class ReportStore(val dir: File) {
    fun write(id: String, json: String) {
        require(isId(id)) { "not a report id: $id" }
        if (!dir.isDirectory && !dir.mkdirs()) throw IOException("cannot create $dir")
        val tmp = File(dir, "$id.tmp")
        try {
            tmp.writeText(json)
            if (!tmp.renameTo(File(dir, "$id.json"))) throw IOException("cannot rename $tmp")
        } catch (e: IOException) {
            tmp.delete()
            throw e
        }
    }

    /**
     * The complete reports, oldest first, as `{"id", "json"}` (contract section 5): the id comes from
     * the file name, so a report whose content is corrupt can still be deleted.
     */
    fun pending(): List<Map<String, String>> =
        (dir.listFiles { file -> file.name.endsWith(".json") && isId(file.name.removeSuffix(".json")) } ?: emptyArray())
            .sortedWith(compareBy({ it.lastModified() }, { it.name }))
            .mapNotNull { file ->
                try {
                    mapOf("id" to file.name.removeSuffix(".json"), "json" to file.readText())
                } catch (_: IOException) {
                    // Deleted meanwhile by another engine's deleteReports.
                    null
                }
            }

    fun delete(ids: Collection<String>) {
        // The ids come over the channel: anything but a UUID could name a file outside the directory.
        ids.filter(::isId).forEach { File(dir, "$it.json").delete() }
    }

    /** Deletes reports, and `.tmp` files a crash left behind, older than [maxAgeMs]. */
    fun deleteOlderThan(maxAgeMs: Long = MAX_AGE_MS, now: Long = System.currentTimeMillis()) {
        dir.listFiles()?.filter { now - it.lastModified() > maxAgeMs }?.forEach { it.delete() }
    }

    companion object {
        const val MAX_AGE_MS = 30L * 24 * 60 * 60 * 1000
        private val ID = Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")

        fun isId(id: String) = ID.matches(id)
    }
}

/** Contract section 2.2 limits, applied here so a report never carries what the server would refuse. */
internal const val MAX_STACK_TRACE = 128 * 1024
internal const val MAX_MESSAGE = 4 * 1024
internal const val MAX_FRAMES = 256

/** A report of contract section 5.1 for the Kotlin-side kinds (`jvm`, `anr`), which have no images. */
internal fun report(
    id: String,
    kind: String,
    atMs: Long,
    exceptionType: String,
    message: String?,
    thread: String,
    stackTrace: String,
    frames: List<JSONObject>,
    metadata: String?,
): JSONObject = JSONObject()
    .put("v", 1)
    .put("id", id)
    .put("kind", kind)
    .put("fatal", true)
    .put("at_ms", atMs)
    .put("exception_type", exceptionType)
    .put("message", message?.take(MAX_MESSAGE) ?: JSONObject.NULL)
    .put("thread", thread)
    .put("stack_trace", stackTrace.take(MAX_STACK_TRACE))
    .put("frames", JSONArray(frames.take(MAX_FRAMES)))
    .put("images", JSONArray())
    .put("metadata", metadataObject(metadata))

/** A Java frame: `symbol` is `class.method`; no module, address or offset. */
internal fun javaFrame(symbol: String, file: String?, line: Int?): JSONObject = JSONObject()
    .put("module", JSONObject.NULL)
    .put("address", JSONObject.NULL)
    .put("offset", JSONObject.NULL)
    .put("symbol", symbol)
    .put("file", file ?: JSONObject.NULL)
    .put("line", line ?: JSONObject.NULL)

private fun metadataObject(json: String?): JSONObject =
    try {
        if (json == null) JSONObject() else JSONObject(json)
    } catch (_: Exception) {
        JSONObject()
    }
