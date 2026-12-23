package app.justyo.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** What waits is always looked at again: by itself, with a network, with Yo in front, whoever ends in that moment. */
class RepeaterTest {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @After fun end() = scope.cancel()

    private fun until(what: String, ms: Long = 5000, done: () -> Boolean) {
        val end = System.nanoTime() + ms * 1_000_000
        while (!done()) { assertTrue(what, System.nanoTime() < end); Thread.sleep(2) }
    }

    /** A Yo is kept after the round saw none, before the loop ended. */
    @Test fun askedAsItEndsItLooksAgain() {
        val waiting = AtomicInteger(0)
        val (looked, kept) = CountDownLatch(1) to CountDownLatch(1)
        var first = true
        val repeater = Repeater(scope) {
            val more = waiting.get() > 0
            if (first) { first = false; looked.countDown(); kept.await() }
            if (more) waiting.decrementAndGet()
            more
        }
        repeater.ask()
        looked.await()
        waiting.set(1); repeater.ask(); kept.countDown()
        until("went") { waiting.get() == 0 }
    }

    @Test fun manyKeptAsItEndsAllGo() {
        val waiting = AtomicInteger(0)
        val repeater = Repeater(scope) { waiting.set(0); false }
        repeat(3000) { n ->
            waiting.incrementAndGet(); repeater.ask()
            until("the $n-th went", 900) { waiting.get() == 0 }
        }
    }

    /** Ended, stopped, or in its long wait: a network or the front brings it back at once. */
    @Test fun aNetworkAlwaysWakesIt() {
        val rounds = AtomicInteger(0)
        var waits = false
        val repeater = Repeater(scope) { rounds.incrementAndGet(); waits }
        repeater.now(); until("looked") { rounds.get() >= 1 }
        waits = true
        for (n in 1..5) { val before = rounds.get(); repeater.now(); until("woken $n", 900) { rounds.get() > before } }
        repeater.stop()
        Thread.sleep(50)
        val stopped = rounds.get()
        Thread.sleep(1200)
        assertEquals("stopped", stopped, rounds.get())
        repeater.now(); until("again after a stop", 900) { rounds.get() > stopped }
    }

    /** A round that fails (the client closed under it) is none that found nothing. */
    @Test fun aFailedRoundIsTriedAgain() {
        val rounds = AtomicInteger(0)
        val done = CountDownLatch(1)
        Repeater(scope) { if (rounds.incrementAndGet() == 1) error("closed"); done.countDown(); false }.ask()
        assertTrue(done.await(5, TimeUnit.SECONDS))
    }

    /** One stopped that ends late does not end the one begun after it. */
    @Test fun aStoppedOneDoesNotEndTheNext() {
        val (inside, go) = CountDownLatch(1) to CountDownLatch(1)
        val rounds = AtomicInteger(0)
        val repeater = Repeater(scope) {
            if (rounds.incrementAndGet() == 1) { inside.countDown(); go.await(); false } else true
        }
        repeater.ask(); inside.await(); repeater.stop()
        repeater.ask(); until("the next runs") { rounds.get() >= 2 }
        go.countDown(); Thread.sleep(100)
        val before = rounds.get()
        repeater.now(); until("still the only one", 900) { rounds.get() > before }
        Thread.sleep(100)
        assertTrue("one at a time: ${rounds.get() - before}", rounds.get() - before <= 2)
        repeater.stop(); Thread.sleep(100)
        val stopped = rounds.get()
        Thread.sleep(1300)
        assertEquals("none runs on beside it", stopped, rounds.get())
    }
}
