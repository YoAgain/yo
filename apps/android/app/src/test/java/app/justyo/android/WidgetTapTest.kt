package app.justyo.android

import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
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
}
