package dev.devfrs.supabase_crashlytics

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException

class JvmCrashHandlerTest {
    @get:Rule
    val temp = TemporaryFolder()

    private val original = Thread.getDefaultUncaughtExceptionHandler()

    @After
    fun restore() {
        Thread.setDefaultUncaughtExceptionHandler(original)
    }

    private class Previous : Thread.UncaughtExceptionHandler {
        val calls = mutableListOf<Pair<Thread, Throwable>>()

        override fun uncaughtException(t: Thread, e: Throwable) {
            calls += t to e
        }
    }

    private fun fail(): Nothing = throw IllegalStateException("cart is empty", IOException("disk gone"))

    @Test
    fun writesTheReportAndThenCallsThePreviousHandler() {
        val store = ReportStore(temp.root)
        val previous = Previous()
        val handler = JvmCrashHandler(store, { """{"install_id":"8f1c","keys":{"screen":"cart"}}""" }, previous)
        val error = runCatching { fail() }.exceptionOrNull()!!
        val thread = Thread("worker-7")
        val before = System.currentTimeMillis()

        handler.uncaughtException(thread, error)

        assertEquals(listOf(thread to error), previous.calls)
        val report = JSONObject(store.pending().single()["json"]!!)
        assertTrue(ReportStore.isId(report.getString("id")))
        assertTrue(File(temp.root, report.getString("id") + ".json").exists())
        assertEquals(1, report.getInt("v"))
        assertEquals("jvm", report.getString("kind"))
        assertEquals(true, report.getBoolean("fatal"))
        assertTrue(report.getLong("at_ms") in before..System.currentTimeMillis())
        assertEquals("java.lang.IllegalStateException", report.getString("exception_type"))
        assertEquals("cart is empty", report.getString("message"))
        assertEquals("worker-7", report.getString("thread"))
        assertTrue(report.getString("stack_trace").contains("Caused by: java.io.IOException: disk gone"))
        val frame = report.getJSONArray("frames").getJSONObject(0)
        assertEquals("dev.devfrs.supabase_crashlytics.JvmCrashHandlerTest.fail", frame.getString("symbol"))
        assertEquals("JvmCrashHandlerTest.kt", frame.getString("file"))
        assertTrue(frame.getInt("line") > 0)
        assertTrue(frame.isNull("module") && frame.isNull("address") && frame.isNull("offset"))
        assertEquals(0, report.getJSONArray("images").length())
        assertEquals("cart", report.getJSONObject("metadata").getJSONObject("keys").getString("screen"))
    }

    @Test
    fun aLongMessageIsCutAndANullOneStaysNull() {
        val store = ReportStore(temp.root)
        val handler = JvmCrashHandler(store, { null }, Previous())

        handler.uncaughtException(Thread.currentThread(), RuntimeException("x".repeat(10_000)))
        handler.uncaughtException(Thread.currentThread(), RuntimeException())

        val reports = store.pending().map { JSONObject(it["json"]!!) }
        assertEquals(setOf(MAX_MESSAGE, -1), reports.map { if (it.isNull("message")) -1 else it.getString("message").length }.toSet())
        assertEquals(0, reports[0].getJSONObject("metadata").length())
    }

    @Test
    fun aStoreThatCannotWriteStillLetsThePreviousHandlerRun() {
        val notADirectory = temp.newFile()
        val previous = Previous()
        val error = RuntimeException("boom")

        JvmCrashHandler(ReportStore(File(notADirectory, "reports")), { "{}" }, previous)
            .uncaughtException(Thread.currentThread(), error)

        assertSame(error, previous.calls.single().second)
    }

    @Test
    fun installingTwiceWrapsThePreviousHandlerOnce() {
        val previous = Previous()
        Thread.setDefaultUncaughtExceptionHandler(previous)
        val store = ReportStore(temp.root)

        JvmCrashHandler.install(store) { null }
        val installed = Thread.getDefaultUncaughtExceptionHandler()
        JvmCrashHandler.install(store) { null }

        assertSame(installed, Thread.getDefaultUncaughtExceptionHandler())
        installed!!.uncaughtException(Thread.currentThread(), RuntimeException())
        assertEquals(1, previous.calls.size)
        assertEquals(1, store.pending().size)
    }
}
