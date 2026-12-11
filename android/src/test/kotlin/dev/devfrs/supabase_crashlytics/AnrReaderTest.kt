package dev.devfrs.supabase_crashlytics

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.IOException

class AnrReaderTest {
    @get:Rule
    val temp = TemporaryFolder()

    private val store by lazy { ReportStore(temp.root) }
    private var last = 0L
    private var exits = listOf<AnrExit>()

    private val lastRun = LastRun(4242, """{"install_id":"8f1c"}""")

    private fun reader(lastRun: LastRun? = this.lastRun, installedAt: Long = 10) =
        AnrReader(store, { exits }, { last }, { last = it }, installedAt, lastRun)

    private fun reports() = store.pending().map { JSONObject(it["json"]!!) }.sortedBy { it.getLong("at_ms") }

    private val trace = """
        ----- pid 4242 at 2026-12-11 10:00:00 -----
        Cmd line: com.example.shop

        "Signal Catcher" daemon prio=10 tid=2 Runnable
          at dalvik.system.NotMain.run(NotMain.java:1)

        "main" prio=5 tid=1 Sleeping
          | group="main" sCount=1 ucsCount=0 flags=1 obj=0x72a1e000 self=0xb400007a
          at java.lang.Thread.sleep(Native method)
          - sleeping on <0x0a6b1c2d> (a java.lang.Object)
          at com.example.shop.CartActivity.onCreate(CartActivity.kt:42)
          at android.app.Activity.performCreate(Unknown Source:16)
          native: #00 pc 000000000004f8b4  /apex/com.android.runtime/lib64/bionic/libc.so (__epoll_pwait+4)

        "HeapTaskDaemon" daemon prio=5 tid=7 Blocked
          at java.lang.Daemons.run(Daemons.java:1)
    """.trimIndent()

    @Test
    fun eachAnrIsReadOnce() {
        exits = listOf(
            AnrExit(4242, 200, "Input dispatching timed out") { trace.byteInputStream() },
            AnrExit(4100, 100, null) { null },
        )

        assertEquals(2, reader().read())
        assertEquals(200L, last)
        assertEquals(0, reader().read())

        exits = exits + AnrExit(4300, 300, "Broadcast of Intent") { null }
        assertEquals(1, reader().read())
        assertEquals(listOf(100L, 200L, 300L), reports().map { it.getLong("at_ms") })
    }

    @Test
    fun aReportHasTheTraceTheMainThreadFramesAndTheMetadataOfTheRunThatHung() {
        exits = listOf(AnrExit(4242, 200, "Input dispatching timed out") { trace.byteInputStream() })

        reader().read()

        val report = reports().single()
        assertEquals("anr", report.getString("kind"))
        assertEquals("ANR", report.getString("exception_type"))
        assertEquals(true, report.getBoolean("fatal"))
        assertEquals("Input dispatching timed out", report.getString("message"))
        assertEquals("main", report.getString("thread"))
        assertEquals(trace, report.getString("stack_trace"))
        assertEquals(0, report.getJSONArray("images").length())
        assertEquals("8f1c", report.getJSONObject("metadata").getString("install_id"))
        assertTrue(!report.has("metadata_at_read"))
        val frames = report.getJSONArray("frames")
        assertEquals(3, frames.length())
        assertEquals("java.lang.Thread.sleep", frames.getJSONObject(0).getString("symbol"))
        assertTrue(frames.getJSONObject(0).isNull("file") && frames.getJSONObject(0).isNull("line"))
        assertEquals("com.example.shop.CartActivity.onCreate", frames.getJSONObject(1).getString("symbol"))
        assertEquals("CartActivity.kt", frames.getJSONObject(1).getString("file"))
        assertEquals(42, frames.getJSONObject(1).getInt("line"))
        assertTrue(frames.getJSONObject(2).isNull("file"))
        assertEquals(16, frames.getJSONObject(2).getInt("line"))
    }

    @Test
    fun aLongTraceIsCut() {
        val long = trace + "\n" + "x".repeat(300 * 1024)
        exits = listOf(AnrExit(4242, 11, null) { long.byteInputStream() })

        reader().read()

        assertEquals(long.take(MAX_STACK_TRACE), reports().single().getString("stack_trace"))
    }

    @Test
    fun aTraceThatCannotBeReadStillGivesAReport() {
        exits = listOf(AnrExit(4242, 11, "hung") { throw IOException("gone") })

        assertEquals(1, reader(lastRun = null).read())

        val report = reports().single()
        assertEquals("", report.getString("stack_trace"))
        assertEquals(0, report.getJSONArray("frames").length())
        assertEquals(0, report.getJSONObject("metadata").length())
    }

    @Test
    fun aFailingSystemServiceReadsNothingAndDoesNotThrow() {
        val failing = AnrReader(store, { throw SecurityException("no") }, { last }, { last = it }, 0, null)

        assertEquals(0, failing.read())
        assertEquals(0L, last)
    }

    @Test
    fun aReportThatCannotBeWrittenIsReadAgainNextTime() {
        exits = listOf(AnrExit(4100, 100, null) { null }, AnrExit(4200, 200, null) { null })
        val broken = AnrReader(ReportStore(temp.newFile()), { exits }, { last }, { last = it }, 0, null)

        assertEquals(0, broken.read())
        assertEquals(0L, last)
        assertEquals(2, reader().read())
    }

    @Test
    fun onlyTheRunThatHungGivesItsMetadata() {
        exits = listOf(AnrExit(4100, 100, null) { null }, AnrExit(4242, 200, null) { null })

        reader().read()

        val (older, newer) = reports()
        assertEquals(0, older.getJSONObject("metadata").length())
        assertEquals("8f1c", newer.getJSONObject("metadata").getString("install_id"))
    }

    @Test
    fun anAnrReadAgainKeepsItsId() {
        exits = listOf(AnrExit(4242, 200, null) { null })
        reader().read()
        val first = store.pending().single()["id"]

        // The process died between writing the report and saving the timestamp.
        last = 0
        reader().read()

        assertEquals(listOf(first), store.pending().map { it["id"] })
        // Another install (or another pid) with an ANR at the same millisecond is another crash.
        last = 0
        reader(installedAt = 11).read()
        assertEquals(2, store.pending().size)
    }

    @Test
    fun exitsFromBeforeTheLastUpdateAreSkipped() {
        exits = listOf(AnrExit(4100, 100, null) { null }, AnrExit(4242, 200, null) { null })

        assertEquals(1, reader(installedAt = 150).read())

        assertEquals(listOf(200L), reports().map { it.getLong("at_ms") })
    }
}
