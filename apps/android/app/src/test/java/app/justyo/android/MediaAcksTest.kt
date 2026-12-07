package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.YoException

/** Stored received media acknowledged at the hub: kept until answered, waiting after a failure, done on a final no. */
class MediaAcksTest {
    private var stored: ByteArray? = null
    private val acks = MediaAcks({ stored }, { stored = it })

    @Test fun keptUntilTheHubAnswers() {
        assertFalse(acks.pending())
        acks.add("0a0b"); acks.add("0c0d"); acks.add("0a0b")
        assertEquals("each once, kept on disk", listOf("0a0b", "0c0d"), MediaAcks({ stored }, { stored = it }).ids())
        val asked = mutableListOf<String>()
        assertTrue(acks.send(0) { asked += it })
        assertEquals(listOf("0a0b", "0c0d"), asked)
        assertFalse(acks.pending())
        assertEquals(null, stored)
    }

    @Test fun laterWaitsLongerAndAFinalNoIsDone() {
        acks.add("0a0b")
        assertFalse(acks.send(0) { throw YoException.Network("offline") })
        var asked = 0
        assertFalse("waits (Backoff)", acks.send(Backoff.waitMs(1) - 1) { asked++ })
        assertEquals(0, asked)
        assertFalse(acks.send(Backoff.waitMs(1)) { throw YoException.Refused(503u) })
        assertTrue(acks.pending())
        assertTrue("then goes", acks.send(10 * Backoff.waitMs(7)) { asked++ })
        assertEquals(1, asked)
        acks.add("0c0d")
        assertTrue("refused for good (a blob gone, 410): done", acks.send(0) { throw YoException.Refused(410u) })
        assertFalse(acks.pending())
    }

    @Test fun neverTwiceAndOnlyWhileTheAccountIsTheSame() {
        // Taking it off the list fails: still never sent again (a second one is another device's fetch).
        var failing = false
        val acks = MediaAcks({ stored }, { if (failing) error("disk") else stored = it })
        acks.add("0a0b"); acks.add("0c0d")
        failing = true
        var asked = 0
        acks.send(0) { asked++ }
        assertEquals(2, asked)
        assertFalse(acks.send(0) { asked++ })
        assertEquals(2, asked)
        acks.add("0a0b")
        assertFalse("acknowledged already", acks.pending())
        // Signed out during the batch: the rest waits.
        var other: ByteArray? = null
        val next = MediaAcks({ other }, { other = it }).apply { add("01"); add("02") }
        var going = true
        var sent = 0
        next.send(0, { going }) { sent++; going = false }
        assertEquals(1, sent)
        assertEquals(listOf("02"), next.ids())
    }
}
