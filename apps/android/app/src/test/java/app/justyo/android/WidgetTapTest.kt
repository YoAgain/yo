package app.justyo.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/** Two quick taps on one friend's widget: each says how its own Yo ended, never the other's. */
class WidgetTapTest {
    @Test fun eachTapSaysItsOwnEnd() = runBlocking<Unit> {
        val ends = MutableSharedFlow<Pair<UUID, String?>>(replay = 16)
        val (one, two, three) = List(3) { UUID.randomUUID() }
        val said = CopyOnWriteArrayList<String>()
        val taps = listOf("1" to one, "2" to two).map { (name, tap) ->
            launch { WidgetSent.follow(ends, { tap }) { said += "$name $it" } }
        }
        while (said.size < 2) delay(10)
        ends.emit(one to "went")
        while (said.size < 3) delay(10)
        delay(200)
        assertEquals("1 went", said.drop(2).single())
        ends.emit(two to "waits")
        while (said.size < 4) delay(10)
        assertEquals("2 waits", said.last())
        taps.forEach { it.cancel() }
        // Over before the widget asked, with nothing to say: it does not go on saying "Sending".
        ends.emit(three to null)
        withTimeout(2_000) { WidgetSent.follow(ends, { three }) { } }
    }

    /** Its work run anew: within the hour the core knows whether its Yo went; later nobody does, and the bar asks. */
    @Test fun aWorkRunAnewLongAfterIsNotSentBlindly() {
        val (at, minute) = 1_000_000_000L to 60_000L
        assertFalse("never ran", YoWork.mayHaveGone(0, at, at + 600 * minute))
        assertFalse(YoWork.mayHaveGone(1, at, at + 50 * minute))
        assertTrue(YoWork.mayHaveGone(1, at, at + 60 * minute))
        assertTrue("the clock was set back", YoWork.mayHaveGone(1, at, at - 1))
        assertTrue("from the build before", YoWork.mayHaveGone(1, 0, at))
    }

    /** Both on one bar: the first's end neither covers what the second says nor takes it away. */
    @Test fun aLaterTapKeepsTheBar() = runBlocking<Unit> {
        val bars = MutableStateFlow(emptyMap<String, WidgetSaid>())
        val go = List(4) { CompletableDeferred<Unit>() }
        val one = launch { bars.tap("LINA", { }) { say -> say("1 Sending"); go[0].complete(Unit); go[1].await(); say("1 Sent") } }
        go[0].await()
        val two = launch { bars.tap("LINA", { }) { say -> say("2 Sending"); go[2].complete(Unit); go[3].await() } }
        go[2].await()
        go[1].complete(Unit)
        one.join()
        assertEquals("2 Sending", bars.value["LINA"]?.words)
        go[3].complete(Unit)
        two.join()
        assertEquals(emptyMap<String, WidgetSaid>(), bars.value)
    }
}
