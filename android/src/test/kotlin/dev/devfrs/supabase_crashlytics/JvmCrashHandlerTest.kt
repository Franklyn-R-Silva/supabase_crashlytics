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

    private fun readCart(): Nothing = throw IOException("disk gone")

    private fun fail(): Nothing =
        try {
            readCart()
        } catch (e: IOException) {
            throw IllegalStateException("cart is empty", e)
        }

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
        // The root cause groups the crash; the whole chain stays in the trace.
        assertEquals("java.io.IOException", report.getString("exception_type"))
        assertEquals("disk gone", report.getString("message"))
        assertEquals("worker-7", report.getString("thread"))
        val trace = report.getString("stack_trace")
        assertTrue(trace.startsWith("java.lang.IllegalStateException: cart is empty"))
        assertTrue(trace.contains("Caused by: java.io.IOException: disk gone"))
        val frame = report.getJSONArray("frames").getJSONObject(0)
        assertEquals("dev.devfrs.supabase_crashlytics.JvmCrashHandlerTest.readCart", frame.getString("symbol"))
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
    fun aCauseLoopEndsAtSomeCause() {
        val store = ReportStore(temp.root)
        val a = RuntimeException("a")
        val b = IllegalStateException("b", a)
        a.initCause(b)

        JvmCrashHandler(store, { null }, Previous()).uncaughtException(Thread.currentThread(), a)

        val type = JSONObject(store.pending().single()["json"]!!).getString("exception_type")
        assertTrue(type == "java.lang.RuntimeException" || type == "java.lang.IllegalStateException")
    }

    @Test
    fun theHandlerIsInstalledOncePerProcessEvenWhenWrappedSince() {
        val store = ReportStore(temp.root)
        // Another test may have installed it already; either way at most one is in the chain.
        JvmCrashHandler.install(store) { null }
        // What another crash SDK installed later does: wrap whatever is there.
        val wrapper = Previous()
        Thread.setDefaultUncaughtExceptionHandler(wrapper)

        JvmCrashHandler.install(store) { null }

        assertSame(wrapper, Thread.getDefaultUncaughtExceptionHandler())
    }
}
