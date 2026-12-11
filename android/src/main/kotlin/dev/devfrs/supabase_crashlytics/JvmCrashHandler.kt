package dev.devfrs.supabase_crashlytics

import java.io.PrintWriter
import java.io.StringWriter
import java.util.UUID

/**
 * Writes a `jvm` report for an uncaught exception, synchronously because the process dies right
 * after, and then hands the exception to the handler that was installed before.
 */
internal class JvmCrashHandler(
    private val store: ReportStore,
    private val metadata: () -> String?,
    private val previous: Thread.UncaughtExceptionHandler?,
) : Thread.UncaughtExceptionHandler {
    override fun uncaughtException(thread: Thread, error: Throwable) {
        try {
            val id = UUID.randomUUID().toString()
            store.write(id, jvmReport(thread, error, id).toString())
        } catch (_: Throwable) {
            // Even an OutOfMemoryError here must not keep the previous handler from running.
        }
        // On Android the previous one is RuntimeInit's, which logs the crash and kills the process.
        if (previous != null) previous.uncaughtException(thread, error) else error.printStackTrace()
    }

    private fun jvmReport(thread: Thread, error: Throwable, id: String) = report(
        id = id,
        kind = "jvm",
        atMs = System.currentTimeMillis(),
        exceptionType = error.javaClass.name,
        message = error.message,
        thread = thread.name,
        stackTrace = StringWriter().also { error.printStackTrace(PrintWriter(it)) }.toString(),
        frames = error.stackTrace.take(MAX_FRAMES).map {
            javaFrame("${it.className}.${it.methodName}", it.fileName, it.lineNumber.takeIf { line -> line >= 0 })
        },
        metadata = metadata(),
    )

    companion object {
        /** Wraps the current default handler; a second call changes nothing. */
        fun install(store: ReportStore, metadata: () -> String?) {
            val current = Thread.getDefaultUncaughtExceptionHandler()
            if (current is JvmCrashHandler) return
            Thread.setDefaultUncaughtExceptionHandler(JvmCrashHandler(store, metadata, current))
        }
    }
}
