package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

/** The hub no longer takes this device: never said after a few 401s or a short time (iOS: hub-refusals.sh). */
class HubRefusalsTest {
    private val start = 1_800_000_000_000L
    private fun after(times: List<Long>) = times.fold(HubRefusals("me")) { r, t -> r.refused(start + t * 1000) }
    private fun lasts(times: List<Long>) = after(times).lasts(start + (times.lastOrNull() ?: 0) * 1000)

    @Test fun onlyManyOverALongTime() {
        assertFalse(lasts(emptyList()))
        assertFalse("a single one", lasts(listOf(0)))
        assertFalse("many within 25 minutes", lasts((0L until 300).map { it * 5 }))
        assertFalse("two, a day apart", lasts(listOf(0, 86_400)))
        assertTrue("every 5 s for 30 minutes", lasts((0L..360).map { it * 5 }))
        assertTrue("one at each short look at Yo", lasts((0L until 10).map { it * 3600 }))
        assertFalse("a clock put back starts anew", lasts((0L until 9).map { it * 3600 } + -60L))
    }

    @Test fun keptOverARestart() {
        val kept = after((0L until 10).map { it * 3600 })
        assertEquals(kept, HubRefusals.of(kept.text()))
        for (bad in listOf(null, "", "1 2", "x 2 me")) assertNull(HubRefusals.of(bad))
    }
}
