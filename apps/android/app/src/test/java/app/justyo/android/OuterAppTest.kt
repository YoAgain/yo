package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.oy.Header

/** `Yo-App` on the wire (`hubRequest`): inside OHTTP only, so the TLS proxy sees no app or version on a wrapped request
 *  or a ticket transfer; direct requests, which the hub reads by it, keep it. */
class OuterAppTest {
    private val app = "yo/android/202612081200 1.1.0+fdroid"
    private val hints = listOf(Header("yo-ohttp-line", "signed"), Header("yo-ohttp-inner", "GET /v1/inbox?wait=25"))

    private fun outer(method: String, path: String, headers: List<Header> = emptyList()) =
        hubRequest("https://hub.example", method, path, headers, ByteArray(3), app).build()

    @Test fun aWrappedRequestNamesNoApp() {
        val request = outer("POST", "/v1/ohttp", hints)
        assertNull(request.header("Yo-App"))
        assertNull(request.header("yo-ohttp-line"))
        assertNull(request.header("yo-ohttp-inner"))
        assertEquals("POST", request.method)
    }

    @Test fun aTicketTransferNamesNoApp() {
        assertNull(outer("PUT", "/v1/blobs/t/AAAA").header("Yo-App"))
        assertNull(outer("GET", "/v1/blobs/t/AAAA").header("Yo-App"))
    }

    @Test fun notEvenOneACallerCarried() {
        val carried = listOf(Header("Yo-App", app))
        assertNull(outer("POST", "/v1/ohttp", carried).header("Yo-App"))
        assertNull(outer("GET", "/v1/blobs/t/AAAA", carried).header("Yo-App"))
    }

    @Test fun directRequestsStillNameIt() {
        for (path in listOf("/.well-known/yo-hub", "/.well-known/yo-ohttp", "/v1/help/messages", "/v1/inbox?wait=0")) {
            assertEquals(path, app, outer("GET", path).header("Yo-App"))
        }
    }
}
