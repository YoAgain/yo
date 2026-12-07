package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Reports the hub refused for good: counted a day with the last status, told once a day in a report of their own. */
class DroppedTest {
    private fun apply(stored: MutableMap<String, Any?>, changes: Map<String, String?>?) {
        for ((key, value) in changes.orEmpty()) if (value == null) stored.remove(key) else stored[key] = value
    }

    @Test fun countedADayWithTheLastStatus() {
        val stored = mutableMapOf<String, Any?>("fallback:20794:x" to 3L)
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        apply(stored, Dropped.add(stored, "2026-12-07", 413))
        apply(stored, Dropped.add(stored, "2026-12-08", 404))
        assertEquals(listOf(Dropped.Day("2026-12-07", 2, 413), Dropped.Day("2026-12-08", 1, 404)), Dropped.days(stored))
        assertEquals("other counts untouched", 3L, stored["fallback:20794:x"])
    }

    @Test fun aWeekAtMostByAge() {
        val stored = mutableMapOf<String, Any?>()
        apply(stored, Dropped.add(stored, "2026-10-01", 400))
        apply(stored, Dropped.add(stored, "2026-12-01", 400))
        assertEquals("months old: gone", listOf("2026-12-01"), Dropped.days(stored).map { it.day })
        for (day in 2..9) apply(stored, Dropped.add(stored, "2026-12-0$day", 400))
        assertEquals((3..9).map { "2026-12-0$it" }, Dropped.days(stored).map { it.day })
        assertEquals("not told once old", (5..9).map { "2026-12-0$it" }, Dropped.days(stored, "2026-12-11").map { it.day })
    }

    @Test fun toldOnceADayInAReportOfTheirOwn() {
        val stored = mutableMapOf<String, Any?>()
        assertNull("nothing dropped: nothing to tell", Dropped.take(stored, "2026-12-07"))
        apply(stored, Dropped.add(stored, "2026-12-06", 413))
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        apply(stored, Dropped.take(stored, "2026-12-07"))
        assertEquals("1 on 2026-12-06, last 4xx: 413; 2 on 2026-12-07, last 4xx: 400", stored[Dropped.REPORT])
        assertTrue("queued: forgotten", Dropped.days(stored).isEmpty())
        // Dropped again the same day: told tomorrow, and only once the one before was answered.
        apply(stored, Dropped.add(stored, "2026-12-07", 404))
        assertNull(Dropped.take(stored, "2026-12-07"))
        assertNull("the one before still waits", Dropped.take(stored, "2026-12-08"))
        stored.remove(Dropped.REPORT)
        apply(stored, Dropped.take(stored, "2026-12-08"))
        assertEquals("1 on 2026-12-07, last 4xx: 404", stored[Dropped.REPORT])
    }

    @Test fun turnedOffForgotten() {
        val stored = mutableMapOf<String, Any?>("enabled" to true)
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        apply(stored, Dropped.take(stored, "2026-12-07"))
        apply(stored, Dropped.add(stored, "2026-12-07", 400))
        apply(stored, Dropped.clear(stored))
        assertEquals(mapOf<String, Any?>("enabled" to true), stored)
    }
}
