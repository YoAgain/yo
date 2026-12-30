package app.justyo.android

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test

/** The viewer counts a video as seen, and lets its time run, once it moves. */
class VideoMovesTest {
    @Test fun byItsOwnClock() = runBlocking {
        assertEquals("a still", false, moves(100) { 0 })
        assertEquals("a still in its middle", false, moves(100) { 700 })
        var asked = 0
        assertEquals("not at once", true, moves(2_000) { if (asked++ < 5) 0 else 40 })
        assertEquals("on from where a finger held it", true, moves(2_000) { 700 + asked++ })
    }
}
