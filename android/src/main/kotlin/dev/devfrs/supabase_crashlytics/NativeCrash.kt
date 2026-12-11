package dev.devfrs.supabase_crashlytics

import java.io.File

/** The signal handler of `src/` (contract section 5.2), through `libsupabase_crashlytics.so`. */
internal object NativeCrash {
    private val loaded: Boolean =
        try {
            System.loadLibrary("supabase_crashlytics")
            true
        } catch (_: UnsatisfiedLinkError) {
            // JVM unit tests, or an ABI the app was not built for: JVM crashes and ANRs still work.
            false
        }

    /** Installs the handler for SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE and SIGTRAP; false if it could not. */
    fun install(reportsDir: File): Boolean = loaded && nativeInstall(reportsDir.path) == 0

    /** Gives the handler the metadata of the next report and a fresh list of loaded modules. */
    fun setMetadata(json: String) {
        // Bytes, not a jstring: JNI's modified UTF-8 would mangle emoji in logs and keys.
        if (loaded) nativeSetMetadata(json.toByteArray(Charsets.UTF_8))
    }

    /** The `crash` test helper for kind `signal`: a SIGSEGV from a null write. Never returns. */
    fun crashForTest(kind: String) {
        require(kind == "signal") { "not a native crash kind: $kind" }
        check(loaded) { "libsupabase_crashlytics.so is not loaded" }
        nativeCrash()
    }

    @JvmStatic private external fun nativeInstall(reportsDir: String): Int

    @JvmStatic private external fun nativeSetMetadata(json: ByteArray)

    @JvmStatic private external fun nativeCrash()
}
