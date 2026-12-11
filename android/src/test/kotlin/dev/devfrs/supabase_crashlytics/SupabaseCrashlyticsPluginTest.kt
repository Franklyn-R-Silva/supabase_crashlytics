package dev.devfrs.supabase_crashlytics

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SupabaseCrashlyticsPluginTest {
    private class Recorder : MethodChannel.Result {
        var value: Any? = "unset"
        var errorCode: String? = null
        var notImplemented = false

        override fun success(result: Any?) {
            value = result
        }

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            this.errorCode = errorCode
        }

        override fun notImplemented() {
            notImplemented = true
        }
    }

    private fun call(plugin: SupabaseCrashlyticsPlugin, method: String, arguments: Any? = null) =
        Recorder().also { plugin.onMethodCall(MethodCall(method, arguments), it) }

    @Test
    fun osVersionNamesTheReleaseAndTheApiLevel() {
        assertEquals("15 (API 35)", SupabaseCrashlyticsPlugin.osVersion("15", 35))
    }

    @Test
    fun setMetadataKeepsThePayload() {
        val plugin = SupabaseCrashlyticsPlugin()
        val payload = mapOf("install_id" to "8f1c", "keys" to mapOf("screen" to "cart"))

        assertNull(call(plugin, "setMetadata", payload).value)
        assertEquals(payload, plugin.metadata)
    }

    @Test
    fun reportsAreEmptyUntilTheHandlersExist() {
        val plugin = SupabaseCrashlyticsPlugin()

        assertEquals(emptyList<Map<String, String>>(), call(plugin, "pendingReports").value)
        assertNull(call(plugin, "deleteReports", mapOf("ids" to listOf("a"))).value)
        assertEquals("unimplemented", call(plugin, "crash", mapOf("kind" to "jvm")).errorCode)
        assertTrue(call(plugin, "unknown").notImplemented)
    }
}
