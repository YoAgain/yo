package app.justyo.android

import uniffi.oy.Header
import uniffi.oy.HttpResult
import uniffi.oy.HttpTransport

/** The way to the hub for one sign-in. [cancelled]: nothing new goes out, above all no registration: a request that hung
 *  while the hub was away and is answered later must not bring the account in after all. A registration on its way
 *  already still counts, and what belongs to it goes through. */
internal class SignInTransport(private val hub: HttpTransport, private val cancelled: () -> Boolean) : HttpTransport by hub {
    @Volatile private var registered = false

    override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult {
        // Inside Oblivious HTTP the request is named by the app's hint, as `HubTransport` reads it.
        val asked = headers.firstOrNull { it.name == "yo-ohttp-inner" }?.value ?: "$method $path"
        val registers = asked.substringBefore('?') == "POST /v1/register"
        // `cut:` is this phone's own end of a request: the core does not try it again.
        if (cancelled() && (registers || !registered)) return HttpResult(0u, byteArrayOf(), "cut: cancelled", emptyList())
        if (registers) registered = true
        return hub.request(method, path, headers, body)
    }
}
