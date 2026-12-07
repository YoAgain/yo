package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.diagnosticWithDropped

/** Reports the hub refused for good: counted a day with the last status, told in the next one taken, then forgotten. */
class DroppedTest {
    private fun apply(stored: MutableMap<String, Any?>, changes: Map<String, String?>) {
        for ((key, value) in changes) if (value == null) stored.remove(key) else stored[key] = value
    }

    @Test fun countedADayWithTheLastStatus() {
        val stored = mutableMapOf<String, Any?>("fallback:20794:x" to 3L)
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        apply(stored, Dropped.add(stored, "2026-12-07", 413))
        apply(stored, Dropped.add(stored, "2026-12-08", 404))
        assertEquals(listOf(Triple("2026-12-07", 2u, 413.toUShort()), Triple("2026-12-08", 1u, 404.toUShort())),
            Dropped.reports(stored).map { Triple(it.day, it.count, it.lastStatus) })
        assertEquals("other counts untouched", 3L, stored["fallback:20794:x"])
    }

    @Test fun aWeekAtMostByAge() {
        val stored = mutableMapOf<String, Any?>()
        apply(stored, Dropped.add(stored, "2026-10-01", 400))
        apply(stored, Dropped.add(stored, "2026-12-01", 400))
        assertEquals("months old: gone", listOf("2026-12-01"), Dropped.reports(stored).map { it.day })
        for (day in 2..9) apply(stored, Dropped.add(stored, "2026-12-0$day", 400))
        assertEquals((3..9).map { "2026-12-0$it" }, Dropped.reports(stored).map { it.day })
        assertEquals("not told once old", (5..9).map { "2026-12-0$it" }, Dropped.reports(stored, "2026-12-11").map { it.day })
    }

    @Test fun toldInTheNextReportThenForgotten() {
        val stored = mutableMapOf<String, Any?>()
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        val told = Dropped.reports(stored)
        val report = diagnosticWithDropped("""{"app":"android/1","domain":"D","code":"c","place":"p"}""", told)!!
        assertTrue(report, report.contains("dropped: 1 on 2026-12-07, last 4xx: 400"))
        // One more dropped while that report was on its way: it stays for the next.
        apply(stored, Dropped.add(stored, "2026-12-07", 404))
        apply(stored, Dropped.forget(stored, told))
        assertEquals(listOf(1u), Dropped.reports(stored).map { it.count })
        apply(stored, Dropped.forget(stored, Dropped.reports(stored)))
        assertTrue(Dropped.reports(stored).isEmpty())
        assertNull("nothing to tell", diagnosticWithDropped("{}", emptyList()))
    }

    @Test fun turnedOffForgotten() {
        val stored = mutableMapOf<String, Any?>("enabled" to true)
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        apply(stored, Dropped.clear(stored))
        assertEquals(mapOf<String, Any?>("enabled" to true), stored)
    }
}
