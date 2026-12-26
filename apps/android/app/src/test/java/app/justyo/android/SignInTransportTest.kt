package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.oy.Header
import uniffi.oy.HttpResult
import uniffi.oy.HttpTransport

/** A sign-in cancelled while its request hangs: the hub back, no registration follows. */
class SignInTransportTest {
    private val sent = mutableListOf<String>()
    private var cancelled = false
    private var during: () -> Unit = {}
    private val hub = object : HttpTransport {
        override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult {
            sent += headers.firstOrNull { it.name == "yo-ohttp-inner" }?.value ?: "$method $path"
            during()
            return HttpResult(200u, byteArrayOf(1), null, emptyList())
        }
        override fun opened(method: String, path: String, status: UShort) { sent += "opened $status" }
    }
    private val line = SignInTransport(hub) { cancelled }
    private fun ask(method: String, path: String) = line.request(method, path, emptyList(), byteArrayOf())
    private fun inside(what: String) = line.request("POST", "/v1/ohttp", listOf(Header("yo-ohttp-inner", what)), byteArrayOf())

    @Test fun cancelledWhileTheFirstRequestHangs() {
        during = { cancelled = true }
        assertEquals(200, ask("GET", "/v1/vault/door").status.toInt())
        val refused = ask("POST", "/v1/register")
        assertEquals(0, refused.status.toInt())
        assertTrue(refused.error!!.startsWith("cut:"))
        inside("POST /v1/register"); inside("GET /v1/vault"); ask("GET", "/v1/ohttp")
        assertEquals(listOf("GET /v1/vault/door"), sent)
    }

    @Test fun aRegistrationOnItsWayIsFinishedButNotMadeAgain() {
        during = { cancelled = true }
        inside("POST /v1/register")
        assertEquals(200, inside("PUT /v1/vault").status.toInt())
        inside("POST /v1/register")
        assertEquals(listOf("POST /v1/register", "PUT /v1/vault"), sent)
    }

    @Test fun notCancelledEverythingGoes() {
        ask("GET", "/v1/vault/door"); ask("POST", "/v1/register"); ask("POST", "/v1/register"); line.opened("GET", "/x", 200u)
        assertEquals(listOf("GET /v1/vault/door", "POST /v1/register", "POST /v1/register", "opened 200"), sent)
    }
}
