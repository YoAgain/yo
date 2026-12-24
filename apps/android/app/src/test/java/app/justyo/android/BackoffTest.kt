package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The waits between tries (as iOS's backoff.sh): never 50 in a row, a tap after the last. */
class BackoffTest {
    @Test fun uploadsWaitLongerEachTimeThenForATap() {
        assertEquals(listOf(30_000L, 60_000L, 120_000L, 240_000L), (1..4).map(Backoff::waitMs))
        assertEquals("half an hour at most", 1_800_000L, Backoff.waitMs(7))
        assertEquals(1_800_000L, Backoff.waitMs(40))
        assertFalse(Backoff.givesUp(Backoff.UPLOAD_TRIES - 1))
        assertTrue("then a tap", Backoff.givesUp(Backoff.UPLOAD_TRIES))
        assertEquals("soon again without a network", listOf(5_000L, 10_000L, 20_000L), (1..3).map(Backoff::offlineMs))
        assertEquals("five minutes at most", 320_000L, Backoff.offlineMs(40))
        assertEquals("at once on new connections, twice", listOf(0L, 0L, 20_000L), (1..3).map { Backoff.offlineMs(it, renewed = true) })
        val waited = (1 until Backoff.UPLOAD_TRIES).sumOf { Backoff.waitMs(it) }
        assertTrue("an hour or two of tries", waited in 3_600_000L..3 * 3_600_000L)
    }
    /** The hub's limit (429) is no failed try: nothing says "Not Sent" or waits for a tap for it. */
    @Test fun aLimitWaitsLongerButNeverForATap() {
        var tries = 0
        repeat(50) { tries = Backoff.limitedTries(tries); assertFalse(Backoff.givesUp(tries)) }
        assertEquals(1_800_000L, Backoff.waitMs(tries))
    }
}
