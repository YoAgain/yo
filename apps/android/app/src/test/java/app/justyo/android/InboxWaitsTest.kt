package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class InboxWaitsTest {
    private fun even() = InboxWaits { it / 2 }
    /** However long the hub was away, Yo in front asks again within seconds of its return; not all phones at once. */
    @Test fun inFrontEveryFewSecondsNotInStep() {
        assertEquals(listOf(1_000L, 5_000L, 5_000L, 5_000L), even().let { waits -> List(4) { waits.next(front = true) } })
        val waits = InboxWaits(); val waited = List(200) { waits.next(front = true) }
        assertTrue("${waited.first()}", waited.first() in 800L..1_200L)
        assertTrue("$waited", waited.drop(1).all { it in 4_000L..6_000L })
        assertTrue("spread", waited.drop(1).max() - waited.drop(1).min() > 1_000L)
    }
    @Test fun inTheBackgroundLongerEachTimeAndShortAgainInFront() {
        val waits = even()
        assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L, 16_000L, 30_000L, 30_000L), List(7) { waits.next(front = false) })
        assertEquals(5_000L, waits.next(front = true))
        assertTrue(waits.answered()); assertFalse("told once", waits.answered())
        assertEquals(1_000L, waits.next(front = true))
    }
    @Test fun theHubsLimitComesFirst() {
        val waits = InboxWaits()
        assertEquals(listOf(5_000L, 10_000L, 20_000L, 40_000L, 60_000L, 60_000L), List(6) { waits.next(front = true, limited = true) })
        waits.answered()
        assertEquals(5_000L, waits.next(front = true, limited = true, network = false))
    }
    @Test fun withoutANetworkItWaitsForOne() {
        val waits = even()
        repeat(20) { assertEquals(60_000L, waits.next(front = true, network = false)) }
        assertEquals("then as after a first failure", 1_000L, waits.next(front = true))
    }
}
