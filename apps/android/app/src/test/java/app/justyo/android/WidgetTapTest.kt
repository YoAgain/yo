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

    /** A broadcast is held until its widgets are drawn, but never past its time, and let go once however it ends. */
    @Test fun aBroadcastIsHeldUntilTheWidgetsAreDrawn() = runBlocking<Unit> {
        val said = CopyOnWriteArrayList<String>()
        holding(5_000, { said += "finish" }) { delay(200); said += "drawn" }.join()
        assertEquals(listOf("drawn", "finish"), said)
        said.clear()
        withTimeout(2_000) { holding(200, { said += "finish" }) { delay(60_000) }.join() }
        assertEquals(listOf("finish"), said)
    }

    /** What did not get drawn, or not in time, is known, so the work after it draws it. */
    @Test fun aWidgetNotDrawnIsKnown() = runBlocking<Unit> {
        assertEquals(true, drawnWithin(2_000) { delay(10) })
        assertEquals(false, drawnWithin(100) { delay(60_000) })
        // Glance's composition ended without a picture; we ourselves go on.
        assertEquals(false, drawnWithin(2_000) { throw kotlinx.coroutines.CancellationException() })
        var after = false
        val mine = launch { drawnWithin(60_000) { delay(60_000) }; after = true }
        delay(50); mine.cancel(); mine.join()
        assertEquals(false, after)
    }

    /** Yo just started, nothing can be drawn yet, several list widgets: the tap's broadcast (10 s) is let go in time. */
    @Test fun aTapNeverOutlivesItsBroadcast() = runBlocking<Unit> {
        val left = CopyOnWriteArrayList<String>()
        suspend fun draw(widget: String, ms: Long) { if (!drawnWithin(ms) { delay(60_000) }) left += widget }
        val bars = MutableStateFlow(emptyMap<String, WidgetSaid>())
        val began = System.nanoTime()
        bars.tap("LINA", tappedFirst({ draw("tapped", it) }, { repeat(3) { draw("other", DRAW_MS) } })) { say ->
            WidgetSent.follow(MutableSharedFlow(), { UUID.randomUUID() }, say)
        }
        val took = (System.nanoTime() - began) / 1_000_000
        assertEquals("$took ms", true, took < 8_000)
        assertEquals("tapped", left.last())
        assertEquals(emptyMap<String, WidgetSaid>(), bars.value)
    }

    /** The other list widgets get the friend's last state too, after the tapped one. */
    @Test fun theOthersAreDrawnAfterTheTapped() = runBlocking<Unit> {
        val drawn = CopyOnWriteArrayList<String>()
        val redraw = tappedFirst({ drawn += "tapped" }, { delay(100); drawn += "other" })
        redraw(1_000); redraw(1_000)
        withTimeout(2_000) { while ("other" !in drawn) delay(10) }
        delay(300)
        assertEquals(listOf("tapped", "tapped", "other"), drawn)
    }

    /** A device without widgets: Android has no manager of them, and the update does not end Yo. */
    @Test fun anUpdateWithoutWidgetsIsNoCrash() {
        assertEquals(0, allWidgets { throw NullPointerException() }.size)
        assertEquals(listOf(7, 7, 7, 7), allWidgets { intArrayOf(7) }.asList())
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
