package dev.devfrs.supabase_crashlytics

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.UUID

class ReportStoreTest {
    @get:Rule
    val temp = TemporaryFolder()

    private val dir by lazy { File(temp.root, "supabase_crashlytics/reports") }
    private val store by lazy { ReportStore(dir) }

    private fun id() = UUID.randomUUID().toString()

    @Test
    fun aReportIsRenamedFromTmpToJson() {
        val id = id()
        store.write(id, """{"id":"$id"}""")

        assertEquals(listOf("$id.json"), dir.list()!!.toList())
        assertEquals(listOf(mapOf("id" to id, "json" to """{"id":"$id"}""")), store.pending())
    }

    @Test
    fun aHalfWrittenReportIsNeverListed() {
        dir.mkdirs()
        File(dir, "${id()}.tmp").writeText("""{"id":""")

        assertEquals(emptyList<Map<String, String>>(), store.pending())
    }

    @Test
    fun aCorruptReportIsListedSoItCanBeDeleted() {
        val id = id()
        dir.mkdirs()
        File(dir, "$id.json").writeText("{\"v\":")
        File(dir, "not-a-report.json").writeText("{}")

        assertEquals(listOf(id), store.pending().map { it["id"] })
        store.delete(listOf(id))
        assertEquals(emptyList<Map<String, String>>(), store.pending())
    }

    @Test
    fun reportsAreListedOldestFirst() {
        val ids = List(3) { id() }
        ids.forEachIndexed { i, id ->
            store.write(id, id)
            File(dir, "$id.json").setLastModified(1_000_000L - i * 1000)
        }

        assertEquals(ids.reversed(), store.pending().map { it["id"] })
    }

    @Test
    fun deleteRemovesTheGivenReportsAndNothingOutside() {
        val keep = id()
        val gone = id()
        store.write(keep, "keep")
        store.write(gone, "gone")
        val outside = File(temp.root, "outside.json").apply { writeText("x") }

        store.delete(listOf(gone, "../../outside", "../outside.json", ""))

        assertEquals(listOf("keep"), store.pending().map { it["json"] })
        assertTrue(outside.exists())
    }

    @Test
    fun filesOlderThanThirtyDaysAreDeleted() {
        val now = 100L * 24 * 60 * 60 * 1000
        val old = id()
        val recent = id()
        store.write(old, "old")
        store.write(recent, "recent")
        val staleTmp = File(dir, "${id()}.tmp").apply { writeText("{") }
        File(dir, "$old.json").setLastModified(now - ReportStore.MAX_AGE_MS - 1000)
        staleTmp.setLastModified(now - ReportStore.MAX_AGE_MS - 1000)
        File(dir, "$recent.json").setLastModified(now - 1000)

        store.deleteOlderThan(now = now)

        assertEquals(listOf("recent"), store.pending().map { it["json"] })
        assertFalse(staleTmp.exists())
    }

    @Test(expected = IllegalArgumentException::class)
    fun anIdThatIsNotAUuidIsRefused() {
        store.write("../x", "{}")
    }

    @Test
    fun aMissingDirectoryListsNothing() {
        assertEquals(emptyList<Map<String, String>>(), store.pending())
        store.deleteOlderThan()
    }
}
