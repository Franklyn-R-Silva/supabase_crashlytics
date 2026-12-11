package dev.devfrs.supabase_crashlytics

import android.content.ContextWrapper
import android.content.SharedPreferences
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.UUID

class SupabaseCrashlyticsPluginTest {
    @get:Rule
    val temp = TemporaryFolder()

    private val original = Thread.getDefaultUncaughtExceptionHandler()

    @After
    fun restore() {
        Thread.setDefaultUncaughtExceptionHandler(original)
        SupabaseCrashlyticsPlugin.metadata = null
    }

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

    /** What a SharedPreferences file holds, without Android. */
    private class Prefs : SharedPreferences, SharedPreferences.Editor {
        val values = mutableMapOf<String, Any?>()

        override fun getAll(): Map<String, *> = values
        override fun getString(key: String, defValue: String?) = values[key] as String? ?: defValue
        override fun getStringSet(key: String, defValues: Set<String>?) = defValues
        override fun getInt(key: String, defValue: Int) = values[key] as Int? ?: defValue
        override fun getLong(key: String, defValue: Long) = values[key] as Long? ?: defValue
        override fun getFloat(key: String, defValue: Float) = defValue
        override fun getBoolean(key: String, defValue: Boolean) = defValue
        override fun contains(key: String) = key in values
        override fun edit() = this
        override fun registerOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener) {}
        override fun unregisterOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener) {}
        override fun putString(key: String, value: String?) = apply { values[key] = value }
        override fun putStringSet(key: String, values: Set<String>?) = this
        override fun putInt(key: String, value: Int) = apply { values[key] = value }
        override fun putLong(key: String, value: Long) = apply { values[key] = value }
        override fun putFloat(key: String, value: Float) = this
        override fun putBoolean(key: String, value: Boolean) = this
        override fun remove(key: String) = apply { values.remove(key) }
        override fun clear() = apply { values.clear() }
        override fun commit() = true
        override fun apply() {}
    }

    private val prefs = Prefs()
    private val files by lazy { temp.newFolder("files") }
    private val context by lazy {
        object : ContextWrapper(null) {
            override fun getFilesDir(): File = files
            override fun getSharedPreferences(name: String, mode: Int): SharedPreferences {
                assertEquals(SupabaseCrashlyticsPlugin.PREFS, name)
                return prefs
            }
        }
    }

    private fun plugin() = SupabaseCrashlyticsPlugin().also { it.context = context }

    private fun call(plugin: SupabaseCrashlyticsPlugin, method: String, arguments: Any? = null) =
        Recorder().also { plugin.onMethodCall(MethodCall(method, arguments), it) }

    private val reports by lazy { File(files, "supabase_crashlytics/reports") }

    @Test
    fun initializeCleansTheReportsDirectoryAndReturnsTheDevice() {
        reports.mkdirs()
        val old = File(reports, "${UUID.randomUUID()}.json").apply {
            writeText("{}")
            setLastModified(System.currentTimeMillis() - ReportStore.MAX_AGE_MS - 60_000)
        }
        val plugin = plugin()

        val device = call(plugin, "initialize", mapOf("reports_dir_name" to "supabase_crashlytics")).value

        assertEquals(setOf("os_version", "model", "manufacturer"), (device as Map<*, *>).keys)
        assertTrue(!old.exists())
    }

    @Test
    fun aReportsDirectoryNameThatIsNotPlainIsRefused() {
        val plugin = plugin()

        for (name in listOf("../x", "a/b", "..", "")) {
            assertEquals(name, "bad_arguments", call(plugin, "initialize", mapOf("reports_dir_name" to name)).errorCode)
        }
    }

    @Test
    fun setMetadataKeepsTheJsonForTheHandlersAndForTheNextLaunch() {
        val plugin = plugin()
        val payload = mapOf("install_id" to "8f1c", "keys" to mapOf("screen" to "cart"), "logs" to listOf<Any>())

        assertNull(call(plugin, "setMetadata", payload).value)

        val json = JSONObject(SupabaseCrashlyticsPlugin.metadata!!)
        assertEquals("cart", json.getJSONObject("keys").getString("screen"))
        assertEquals(SupabaseCrashlyticsPlugin.metadata, prefs.values["metadata"])
        assertTrue("metadata.pid" in prefs.values)
    }

    @Test
    fun pendingReportsListsAndDeleteReportsDeletes() {
        val plugin = plugin()
        assertEquals(emptyList<Any>(), call(plugin, "pendingReports").value)
        call(plugin, "initialize", mapOf("reports_dir_name" to "supabase_crashlytics"))
        val id = UUID.randomUUID().toString()
        // What the signal handler leaves.
        reports.mkdirs()
        File(reports, "$id.json").writeText("""{"id":"$id"}""")

        assertEquals(listOf(mapOf("id" to id, "json" to """{"id":"$id"}""")), call(plugin, "pendingReports").value)
        assertNull(call(plugin, "deleteReports", mapOf("ids" to listOf("../../files", 7, id))).value)
        assertEquals(emptyList<Any>(), call(plugin, "pendingReports").value)
        assertTrue(files.exists())
    }

    @Test
    fun crashRefusesKindsAndroidDoesNotHave() {
        val plugin = plugin()

        assertEquals("unsupported_kind", call(plugin, "crash", mapOf("kind" to "nsexception")).errorCode)
        // No libsupabase_crashlytics.so in a JVM test.
        assertEquals("unavailable", call(plugin, "crash", mapOf("kind" to "signal")).errorCode)
        assertTrue(call(plugin, "unknown").notImplemented)
    }

    @Test
    fun osVersionNamesTheReleaseAndTheApiLevel() {
        assertEquals("15 (API 35)", DeviceInfo.osVersion("15", 35))
    }
}
