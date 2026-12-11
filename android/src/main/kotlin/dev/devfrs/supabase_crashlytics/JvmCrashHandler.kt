package dev.devfrs.supabase_crashlytics

import java.io.PrintWriter
import java.io.StringWriter
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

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

    private fun jvmReport(thread: Thread, error: Throwable, id: String): org.json.JSONObject {
        // The innermost cause says what went wrong; wrappers such as RuntimeException("Unable to
        // start activity", cause) would put unrelated crashes in one issue. The whole chain stays
        // in stack_trace.
        var root = error
        for (i in 0 until MAX_CAUSES) root = root.cause ?: break
        return report(
            id = id,
            kind = "jvm",
            atMs = System.currentTimeMillis(),
            exceptionType = root.javaClass.name,
            message = root.message,
            thread = thread.name,
            stackTrace = StringWriter().also { error.printStackTrace(PrintWriter(it)) }.toString(),
            frames = root.stackTrace.take(MAX_FRAMES).map {
                javaFrame("${it.className}.${it.methodName}", it.fileName, it.lineNumber.takeIf { line -> line >= 0 })
            },
            metadata = metadata(),
        )
    }

    companion object {
        // A cause chain can loop (initCause on an ancestor); this many is deeper than any real one.
        private const val MAX_CAUSES = 64
        private val installed = AtomicBoolean(false)

        /**
         * Wraps the current default handler, once per process: a second engine, or another SDK that
         * wrapped this handler since, must not get a second one in the chain (one report per crash).
         */
        fun install(store: ReportStore, metadata: () -> String?) {
            if (!installed.compareAndSet(false, true)) return
            Thread.setDefaultUncaughtExceptionHandler(
                JvmCrashHandler(store, metadata, Thread.getDefaultUncaughtExceptionHandler()),
            )
        }
    }
}
