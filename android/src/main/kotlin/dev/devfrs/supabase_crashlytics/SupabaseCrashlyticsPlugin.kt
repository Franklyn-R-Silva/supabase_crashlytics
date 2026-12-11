package dev.devfrs.supabase_crashlytics

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import org.json.JSONObject
import java.io.File

/** The `supabase_crashlytics` method channel of docs/contract.md section 5. */
class SupabaseCrashlyticsPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    internal var context: Context? = null
    private var store: ReportStore? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        val messenger = binding.binaryMessenger
        // Off the main thread: initialize reads ANR traces and every call touches files.
        channel = MethodChannel(messenger, CHANNEL, StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue())
            .also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initialize" -> {
                val name = call.argument<String>("reports_dir_name") ?: DEFAULT_DIR
                // Only a plain name, so it cannot point outside the app's files.
                if (!DIR_NAME.matches(name) || name.all { it == '.' }) {
                    result.error("bad_arguments", "reports_dir_name must be a plain directory name", null)
                } else {
                    result.success(initialize(checkNotNull(context), name))
                }
            }
            "setMetadata" -> {
                setMetadata(checkNotNull(context), call.arguments as? Map<*, *> ?: emptyMap<String, Any?>())
                result.success(null)
            }
            "pendingReports" -> result.success(store?.pending() ?: emptyList<Map<String, String>>())
            "deleteReports" -> {
                store?.delete(call.argument<List<*>>("ids")?.filterIsInstance<String>() ?: emptyList())
                result.success(null)
            }
            "crash" -> crash(call.argument<String>("kind"), result)
            else -> result.notImplemented()
        }
    }

    private fun initialize(context: Context, dirName: String): Map<String, Any?> {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        // Read before this run's first setMetadata replaces it: the metadata of the run that may
        // have ended in an ANR.
        val lastRun = prefs.getString(LAST_METADATA, null)?.let { LastRun(prefs.getInt(LAST_PID, 0), it) }
        val dir = File(File(context.filesDir, dirName), "reports")
        val store = ReportStore(dir).also { store = it }
        store.deleteOlderThan()
        JvmCrashHandler.install(store) { metadata }
        NativeCrash.install(dir)
        try {
            AnrReader.of(context, store, lastRun)?.read()
        } catch (_: Exception) {
            // No package info: the ANRs are read at the next launch.
        }
        return DeviceInfo.current()
    }

    private fun setMetadata(context: Context, payload: Map<*, *>) {
        val json = JSONObject(payload).toString()
        metadata = json
        NativeCrash.setMetadata(json)
        // At most every 250 ms (the Dart side throttles), on the channel's background thread.
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(LAST_METADATA, json)
            .putInt(LAST_PID, Process.myPid())
            .commit()
    }

    private fun crash(kind: String?, result: MethodChannel.Result) {
        when (kind) {
            // On the main thread: a method call handler's exception is only sent back to Dart.
            "jvm" -> Handler(Looper.getMainLooper()).post {
                throw IllegalStateException("supabase_crashlytics: test crash requested from Dart")
            }
            "signal" ->
                try {
                    NativeCrash.crashForTest(kind)
                } catch (e: IllegalStateException) {
                    result.error("unavailable", e.message, null)
                }
            "anr" -> Handler(Looper.getMainLooper()).post {
                Thread.sleep(ANR_MS)
                result.success(null)
            }
            else -> result.error("unsupported_kind", "no native crash of kind $kind on Android", null)
        }
    }

    companion object {
        const val CHANNEL = "supabase_crashlytics"

        /** The plugin's own SharedPreferences file, apart from the app's. */
        internal const val PREFS = "dev.devfrs.supabase_crashlytics"
        private const val LAST_METADATA = "metadata"
        private const val LAST_PID = "metadata.pid"
        private const val DEFAULT_DIR = "supabase_crashlytics"
        private const val ANR_MS = 10_000L
        private val DIR_NAME = Regex("[A-Za-z0-9._-]+")

        /** The last `setMetadata` payload as JSON, process-wide: the JVM handler serves every engine. */
        @Volatile
        internal var metadata: String? = null
    }
}
