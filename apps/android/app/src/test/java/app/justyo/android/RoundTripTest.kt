@file:OptIn(InternalCoroutinesApi::class)
package app.justyo.android

import app.justyo.android.RoundTrip.Note.Result
import app.justyo.android.RoundTrip.Note.Waiting
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Delay
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The taps on a title (iOS tests/RoundTrip.swift): each shows and ends in an answer, one measurement at a time. */
class RoundTripTest {
    /** One thread whose time moves only by [pass]. */
    private class Clock : CoroutineDispatcher(), Delay {
        private var now = 0L
        private val ready = ArrayDeque<Runnable>()
        private val later = mutableListOf<Pair<Long, CancellableContinuation<Unit>>>()
        override fun dispatch(context: CoroutineContext, block: Runnable) { ready.add(block) }
        override fun scheduleResumeAfterDelay(timeMillis: Long, continuation: CancellableContinuation<Unit>) {
            later.add(now + timeMillis to continuation)
        }
        private fun settle() { while (true) (ready.removeFirstOrNull() ?: return).run() }
        fun pass(ms: Long) {
            settle()
            val end = now + ms
            while (true) {
                val next = later.minByOrNull { it.first }?.takeIf { it.first <= end } ?: break
                later.remove(next)
                now = next.first
                next.second.resumeWith(kotlin.Result.success(Unit))
                settle()
            }
            now = end
        }
    }

    private val clock = Clock()
    private val trip = RoundTrip(CoroutineScope(SupervisorJob() + clock))
    private val me = 1L
    private var began = 0
    private var atOnce = 0
    private var most = 0
    private var takes = 200L
    private var answer: ULong? = 200u

    private fun tap(session: Long? = me, quiet: Boolean = false) = trip.start(session, quiet) {
        began++; atOnce++; most = maxOf(most, atOnce)
        val result = answer
        delay(takes)
        atOnce--
        result
    }

    @Test fun oneTap() {
        tap()
        assertEquals(Waiting(null), trip.note)
        clock.pass(250)
        assertEquals(Result(200u), trip.note)
        clock.pass(2000)
        assertNull(trip.note)
        assertEquals(1, trip.told)
    }

    @Test fun fiftyQuickTaps() {
        repeat(50) {
            tap()
            assertTrue("tap $it shows", trip.note != null && trip.note != Result(null))
            clock.pass(100)
        }
        assertEquals("one at a time", 1, most)
        assertTrue("a pause between two: $began in 5 s", began in 4..5)
        clock.pass(5000)
        assertNull(trip.note)
        assertFalse(trip.running)
    }

    @Test fun rightAfterAResultItShowsAgain() {
        tap(); clock.pass(1100)
        tap()
        assertEquals(Result(200u), trip.note)
        clock.pass(1900)
        assertEquals("for its whole time", Result(200u), trip.note)
        assertEquals(1, began)
        tap()
        assertEquals("the old number until the new one", Waiting(200u), trip.note)
        clock.pass(5000)
        assertEquals(2, began)
        assertNull(trip.note)
    }

    @Test fun aTapDuringAQuietOneTakesItsResult() {
        tap(quiet = true); clock.pass(100)
        assertTrue(trip.running)
        assertNull(trip.note)
        tap()
        assertEquals(Waiting(null), trip.note)
        clock.pass(150)
        assertEquals(Result(200u), trip.note)
        assertEquals(1, began)
        clock.pass(3000)
        tap(quiet = true); clock.pass(1000)
        assertNull("the next quiet one is quiet", trip.note)
        assertEquals(1, trip.told)
        assertEquals(2, began)
    }

    /** Signed out while it waits: nothing of it shows, is told or stands in Status, nor at the next one's. */
    @Test fun signedOutWhileItWaits() {
        tap(); clock.pass(100)
        trip.signedOut(me); clock.pass(0)
        assertNull(trip.note)
        assertFalse(trip.running || trip.measured || trip.isOf(me))
        clock.pass(20_000)
        assertNull("the late answer", trip.note)
        assertNull(trip.milliseconds)
        assertEquals("no haptic", 0, trip.told)
        tap(2)
        assertEquals(Waiting(null), trip.note)
        clock.pass(250)
        assertEquals(Result(200u), trip.note)
        assertEquals(2, began)
    }

    /** Signed out with a result on the screen: gone at once; the next one's Status row starts from nothing. */
    @Test fun signedOutWithAResult() {
        tap(); clock.pass(250)
        assertTrue(trip.measured && trip.isOf(me))
        trip.signedOut(me); clock.pass(0)
        assertNull(trip.note)
        assertFalse(trip.measured)
        tap(2, quiet = true)
        assertTrue("measured at once, not a second later", trip.running && trip.isOf(2))
        clock.pass(250)
        assertNull("quiet", trip.note)
        assertEquals(1, trip.told)
    }

    /** The end of the session before gets its turn only after the next one's tap: that one's measurement stays. */
    @Test fun aLateEndLeavesTheNextOne() {
        tap(); clock.pass(100)
        trip.signedOut(me); tap(2)
        clock.pass(250)
        assertEquals(Result(200u), trip.note)
        assertEquals(1, trip.told)
    }

    @Test fun withoutAClient() {
        tap(null)
        assertEquals(Result(null), trip.note)
        assertTrue(trip.measured && trip.isOf(null))
        assertEquals(0, began)
        tap()
        assertEquals(Waiting(null), trip.note)
        clock.pass(250)
        assertEquals(Result(200u), trip.note)
    }

    @Test fun withoutANetwork() {
        takes = 0; answer = null
        repeat(50) {
            tap()
            assertTrue(trip.note != null)
            clock.pass(20)
            assertEquals(Result(null), trip.note)
        }
        assertEquals("no queue", 1, began)
        answer = 90u
        clock.pass(1000)
        tap(); clock.pass(20)
        assertEquals("back", Result(90u), trip.note)
    }

    @Test fun aCoreThatHangs() {
        takes = 30_000
        tap(); clock.pass(11_900)
        assertEquals(Waiting(null), trip.note)
        clock.pass(200)
        assertEquals(Result(null), trip.note)
        clock.pass(3000)
        tap()
        assertEquals("said again", Result(null), trip.note)
        assertEquals("none beside it", 1, began)
        takes = 200
        clock.pass(20_000)
        assertFalse(trip.running)
        assertEquals(1, trip.told)
        tap(); clock.pass(250)
        assertEquals(Result(200u), trip.note)
    }

    @Test fun anotherAccountMeanwhile() {
        takes = 3000; answer = 3000u
        tap(); clock.pass(1000)
        val other = 2L
        takes = 4000; answer = 4000u
        tap(other)
        assertEquals(Waiting(null), trip.note)
        clock.pass(2500)
        assertEquals("not the first one's answer", Waiting(null), trip.note)
        assertTrue(trip.running && trip.isOf(other) && !trip.isOf(me))
        clock.pass(2000)
        assertEquals(Result(4000u), trip.note)
        assertEquals(1, trip.told)
        tap(null)
        assertEquals(Result(null), trip.note)
    }
}
