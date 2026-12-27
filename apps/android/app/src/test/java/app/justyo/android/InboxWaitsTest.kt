package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.YoException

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
    /** New senders the hub does not name yet: as long as the core says, never longer each time, and no failed try. */
    @Test fun newSendersWaitAsTheCoreSays() {
        val waits = even()
        assertEquals(List(9) { 45_000L }, List(9) { waits.next(front = it % 2 == 0, limited = true, parked = 45_000L) })
        assertFalse("nothing failed", waits.answered())
        waits.next(front = true, parked = 2_000L)
        assertEquals("another trouble's own begins at its first", 5_000L, waits.next(front = true, limited = true))
        val busy = YoException.Refused(429u)
        assertEquals(listOf(2_000L, 2_000L, 30_500L, 60_000L, 60_000L, 60_000L),
            listOf(0uL, 1_500uL, 30_500uL, 60_000uL, 86_400_000uL, ULong.MAX_VALUE).map { ms -> parkedWait(busy) { ms } })
        assertNull("nothing of theirs is kept: the hub's own limit", parkedWait(busy) { null })
        assertNull(parkedWait(YoException.Refused(503u)) { 5_000uL })
        assertNull(parkedWait(YoException.Network("gone")) { 5_000uL })
    }
    @Test fun withoutANetworkItWaitsForOne() {
        val waits = even()
        repeat(20) { assertEquals(60_000L, waits.next(front = true, network = false)) }
        assertEquals("then as after a first failure", 1_000L, waits.next(front = true))
    }
}
