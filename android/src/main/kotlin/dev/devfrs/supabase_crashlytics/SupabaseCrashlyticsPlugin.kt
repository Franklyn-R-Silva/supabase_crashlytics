package dev.devfrs.supabase_crashlytics

import android.os.Build
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** The `supabase_crashlytics` method channel of docs/contract.md section 5. */
class SupabaseCrashlyticsPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null

    /** The last `setMetadata` payload, which the crash handlers copy into reports. */
    @Volatile
    var metadata: Map<*, *>? = null
        private set

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "initialize" -> result.success(
                mapOf(
                    "os_version" to osVersion(Build.VERSION.RELEASE, Build.VERSION.SDK_INT),
                    "model" to Build.MODEL,
                    "manufacturer" to Build.MANUFACTURER,
                ),
            )
            "setMetadata" -> {
                metadata = call.arguments as? Map<*, *>
                result.success(null)
            }
            "pendingReports" -> result.success(emptyList<Map<String, String>>())
            "deleteReports" -> result.success(null)
            "crash" -> result.error("unimplemented", "crash is not implemented yet", null)
            else -> result.notImplemented()
        }
    }

    companion object {
        const val CHANNEL = "supabase_crashlytics"

        /** `15 (API 35)`: the release name alone does not tell previews and patch levels apart. */
        fun osVersion(release: String?, sdkInt: Int): String = "$release (API $sdkInt)"
    }
}
