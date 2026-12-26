package app.justyo.android

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** The first Yo to a friend just added does not wait for the hub to take the list. */
class FriendAddedTest {
    private val steps = mutableListOf<String>()
    private fun add(kept: () -> String = { "kept" }, stored: () -> Unit = {}) = runBlocking {
        friendAdded({ kept().also { steps += it } }, { steps += "yo after $it" }, { steps += "stored"; stored() })
    }

    @Test fun theYoBeginsBeforeTheHubIsAsked() { add(); assertEquals(listOf("kept", "yo after kept", "stored"), steps) }

    @Test fun yoEndedWhileTheHubDoesNotAnswer() {
        assertThrows(InterruptedException::class.java) { add(stored = { throw InterruptedException() }) }
        assertEquals("yo after kept", steps[1])
    }

    @Test fun aFriendNotKeptGetsNoYo() {
        assertThrows(IOException::class.java) { add(kept = { throw IOException("ENOSPC") }) }
        assertEquals(emptyList<String>(), steps)
    }
}
