package app.justyo.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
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

    /** Another friend chosen, the launcher still showing the old one: a tap on that one sends nothing. */
    @Test fun aTapNeverMeetsAFriendNoLongerChosen() = runBlocking<Unit> {
        val friends = listOf("ANNA", "BEN", "LINA")
        suspend fun counts(key: String, vararg picks: String) = widgetTapCounts(key, picks.asList()) { friends }
        assertEquals(false, counts("ANNA", "LINA"))
        assertEquals(true, counts("LINA", "LINA"))
        // None chosen, or none of them there any more: the widget shows everyone.
        assertEquals(true, counts("ANNA"))
        assertEquals(true, counts("ANNA", "GONE"))
        // A chosen one does not wait for the list.
        assertEquals(true, widgetTapCounts("LINA", listOf("LINA")) { error("asked") })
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
