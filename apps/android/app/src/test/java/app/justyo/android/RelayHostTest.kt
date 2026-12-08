package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.oy.Header

/** The nearest node's relay host on the wire (`hubRequest`, Oy spec 4.1 Relay): the core's `oy-relay-host` sends an
 *  OHTTP post or a ticket transfer there and nothing else; the hint itself is never sent. */
class RelayHostTest {
    private val relay = listOf(Header("oy-relay-host", "hub-2.hub.example"))

    private fun outer(method: String, path: String, headers: List<Header> = relay) =
        hubRequest("https://hub.hub.example", method, path, headers, ByteArray(3), "yo/android/1").build()

    @Test fun ohttpAndTicketsGoToTheRelay() {
        for ((method, path) in listOf("POST" to "/v1/ohttp", "PUT" to "/v1/blobs/t/AAAA", "GET" to "/v1/blobs/t/AAAA")) {
            val request = outer(method, path)
            assertEquals(path, "https://hub-2.hub.example$path", request.url.toString())
            assertNull(path, request.header("oy-relay-host"))
        }
    }

    @Test fun nothingElseEverDoes() {
        for (path in listOf("/.well-known/yo-hub", "/.well-known/yo-ohttp", "/v1/help/messages", "/v1/inbox?wait=0",
            "/v1/inbox/abc", "/v1/blobs/abc")) {
            val request = outer("GET", path)
            assertEquals(path, "https://hub.hub.example$path", request.url.toString())
            assertNull(path, request.header("oy-relay-host"))
        }
    }

    @Test fun withoutARelayTheHub() {
        assertEquals("https://hub.hub.example/v1/ohttp", outer("POST", "/v1/ohttp", emptyList()).url.toString())
        // A host OkHttp refuses: the hub, never a broken URL.
        val bad = listOf(Header("oy-relay-host", "bad host/x"))
        assertEquals("https://hub.hub.example/v1/ohttp", outer("POST", "/v1/ohttp", bad).url.toString())
    }
}
