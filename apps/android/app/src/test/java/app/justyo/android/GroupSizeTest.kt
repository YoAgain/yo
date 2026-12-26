package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The most members of a group (as iOS's group-size.sh): chosen past a limit that came lower, and how the hub is asked. */
class GroupSizeTest {
    @Test fun chosenPastALowerLimitIsTooMany() {
        assertEquals("full", 0, groupOver(19, 20))
        assertEquals("chosen before the hub said 10", 3, groupOver(12, 10))
    }

    @Test fun theHubIsAskedForASheetInEightSeconds() {
        val asked = mutableListOf<Pair<String, Long>>()
        val answer = PublicTransport(8) { path, seconds -> asked += path to seconds; 404 to "none" }
            .request("GET", "/.well-known/yo-hub", emptyList(), byteArrayOf())
        assertEquals(listOf("/.well-known/yo-hub" to 8L), asked)
        assertEquals(404.toUShort(), answer.status)
        assertNull("answered: the core takes 20", answer.error)
        val none = PublicTransport(8) { _, _ -> throw java.io.InterruptedIOException("timeout") }
            .request("GET", "/.well-known/yo-hub", emptyList(), byteArrayOf())
        assertEquals("no answer: the client keeps its limit", "InterruptedIOException", none.error)
    }

    @Test fun answeredTransportReusesOneWellKnownResponse() {
        val body = """{"link":true,"group_send":true}"""
        val answered = AnsweredTransport(200, body).request("GET", "/.well-known/yo-hub", emptyList(), byteArrayOf())
        assertEquals(200.toUShort(), answered.status)
        assertEquals(body, answered.body.decodeToString())
        assertNull(answered.error)
    }
}
