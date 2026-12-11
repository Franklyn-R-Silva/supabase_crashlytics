package dev.devfrs.supabase_crashlytics

import android.annotation.TargetApi
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import java.io.InputStream
import java.util.UUID

/** One `REASON_ANR` exit of an earlier process, as [ApplicationExitInfo] describes it. */
internal class AnrExit(val pid: Int, val timestamp: Long, val description: String?, val trace: () -> InputStream?)

/** The pid of the previous process and the last `setMetadata` JSON it received. */
internal class LastRun(val pid: Int, val metadata: String)

/**
 * Turns the ANRs that ended earlier processes of this app into `anr` reports, each once: the
 * timestamp of the newest one read is remembered.
 *
 * A report carries the metadata of the run that hung when that run was [lastRun] (its pid), and
 * `{}` otherwise.
 */
internal class AnrReader(
    private val store: ReportStore,
    private val exits: () -> List<AnrExit>,
    private val lastRead: () -> Long,
    private val saveLastRead: (Long) -> Unit,
    /** The package's `lastUpdateTime`: earlier exits belong to another version of the app. */
    private val installedAt: Long,
    private val lastRun: LastRun?,
) {
    /** Writes the reports of the exits not read yet; returns how many. Never throws. */
    fun read(): Int {
        var written = 0
        try {
            val since = maxOf(lastRead(), installedAt)
            for (exit in exits().filter { it.timestamp > since }.sortedBy { it.timestamp }) {
                // The same exit always gets the same id, so a report read twice (the process died
                // before saveLastRead) is one crash on the server. installedAt and pid keep ids of
                // ANRs at the same millisecond on other devices apart.
                val id = UUID.nameUUIDFromBytes("anr:$installedAt:${exit.pid}:${exit.timestamp}".toByteArray()).toString()
                val trace = readTrace(exit)
                val report = report(
                    id = id,
                    kind = "anr",
                    atMs = exit.timestamp,
                    exceptionType = "ANR",
                    message = exit.description,
                    thread = "main",
                    stackTrace = trace ?: "",
                    frames = trace?.let(::mainThreadFrames) ?: emptyList(),
                    metadata = lastRun?.takeIf { it.pid == exit.pid }?.metadata,
                )
                store.write(id, report.toString())
                saveLastRead(exit.timestamp)
                written++
            }
        } catch (_: Exception) {
            // The system service or the disk failed: what was not saved is read again next launch.
        }
        return written
    }

    companion object {
        private const val LAST_READ = "anr.last_timestamp"
        private val FRAME = Regex("""^\s+at (.+)\((.*?)(?::(\d+))?\)$""")

        /** Null below Android 11, which keeps no exit reasons. */
        fun of(context: Context, store: ReportStore, lastRun: LastRun?): AnrReader? {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
            val prefs = context.getSharedPreferences(SupabaseCrashlyticsPlugin.PREFS, Context.MODE_PRIVATE)
            @Suppress("DEPRECATION") // The PackageInfoFlags overload is API 33+.
            val installedAt = context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime
            return AnrReader(
                store,
                exits = { anrExits(context) },
                lastRead = { prefs.getLong(LAST_READ, 0L) },
                saveLastRead = { prefs.edit().putLong(LAST_READ, it).commit() },
                installedAt = installedAt,
                lastRun = lastRun,
            )
        }

        @TargetApi(Build.VERSION_CODES.R)
        private fun anrExits(context: Context): List<AnrExit> {
            val manager = context.getSystemService(ActivityManager::class.java) ?: return emptyList()
            return manager.getHistoricalProcessExitReasons(context.packageName, 0, 0)
                .filter { it.reason == ApplicationExitInfo.REASON_ANR }
                .map { AnrExit(it.pid, it.timestamp, it.description) { it.traceInputStream } }
        }

        private fun readTrace(exit: AnrExit): String? =
            try {
                exit.trace()?.use { input ->
                    val bytes = ByteArray(MAX_STACK_TRACE)
                    var n = 0
                    while (n < bytes.size) {
                        val read = input.read(bytes, n, bytes.size - n)
                        if (read < 0) break
                        n += read
                    }
                    String(bytes, 0, n, Charsets.UTF_8)
                }
            } catch (_: Exception) {
                null
            }

        /** The `at` lines of the `"main"` thread in an ANR trace, so ANRs group by where the app hung. */
        fun mainThreadFrames(trace: String) =
            trace.lineSequence()
                .dropWhile { !it.startsWith("\"main\"") }
                .drop(1)
                .takeWhile { it.isNotBlank() }
                .mapNotNull { FRAME.matchEntire(it) }
                .take(MAX_FRAMES)
                .map { match ->
                    val (symbol, file, line) = match.destructured
                    // "Native method" and "Unknown Source" are not file names.
                    javaFrame(symbol, file.takeUnless { it.isEmpty() || ' ' in it }, line.toIntOrNull())
                }
                .toList()
    }
}
