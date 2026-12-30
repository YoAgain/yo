package app.justyo.android

import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import uniffi.oy.HttpTransport
import uniffi.oy.Header
import uniffi.oy.HttpResult
import uniffi.oy.anonymousRequest
import uniffi.yo.*

class HubTransport(
    private val unreachable: String,
    /** A request was answered or not, and when it started (System.nanoTime). */
    private val reached: (Boolean, Long) -> Unit = { _, _ -> },
    /** TLS refused the hub's certificate for its dates: the hub is there, the phone's clock is off. */
    private val clockOff: (Long) -> Unit = {},
    /** The hub answers, but not on the connections there were: what waits is asked again. */
    private val anew: () -> Unit = {},
    /** The connection is kept in the background too. */
    private val kept: () -> Boolean = { false },
    private val unsupported: () -> Unit,
) : HttpTransport {
    private val stopped = AtomicBoolean(false)
    private val lines: HubLines = HubLines(others = Quic::renew, off = { offMain(it) }) { plain(it) }
    private val unanswered = Unanswered(lines, front = { lines.front }, there = ::there, ready = anew, beside = ::beside, sent = ::left)
    private fun left() = android.net.TrafficStats.getUidTxBytes(android.os.Process.myUid())
    /** New connections for an upload beside one that hangs, if the hub answers there within 1.5 s, TLS and all. */
    private fun beside(): UploadRace.Lines? {
        val own = lines.beside()
        val quick = own.signed.newBuilder().callTimeout(1_500, TimeUnit.MILLISECONDS).build()
        val ok = runCatching { quick.newCall(Request.Builder().url(Hub.url.trimEnd('/') + "/.well-known/yo-hub").header("Yo-App", YO_APP_WIRE).build())
            .execute().use { it.code == 200 } }.getOrDefault(false)
        HubTrail.note?.invoke("an upload is silent, the hub ${if (ok) "answers: again beside it" else "is not quick"}")
        return own.takeIf { ok } ?: null.also { own.close() }
    }
    private fun there(): Boolean {
        val started = System.nanoTime()
        val client = lines.apart(5_000)
        val ok = runCatching { client.newCall(Request.Builder().url(Hub.url.trimEnd('/') + "/.well-known/yo-hub").header("Yo-App", YO_APP_WIRE).build())
            .execute().use { it.code == 200 } }.getOrDefault(false)
        client.connectionPool.evictAll()
        HubTrail.note?.invoke("no answer; asked apart: ${if (ok) "there, connections replaced" else "nothing"}")
        // First: what ends now on the old connections says nothing about the hub.
        if (ok) reached(true, started)
        return ok
    }
    // The hub holds a sync up to 25 s without a byte: OkHttp's default 10-s read timeout cut every one of them, so the
    // listener only backed off (up to 30 s between tries) and Status said "Waiting". The call timeout bounds it instead.
    // HTTP/2 pings every 15 s: a connection the network dropped silently (a NAT that forgot it, a suspended phone) fails
    // its ping and is replaced, instead of holding a Yo until the read timeout.
    // The play build hands each line's requests to its own Cronet engine once one is there (HTTP/3, Quic.kt); OkHttp's
    // pool (5 minutes idle) and pings stay the way for the floss build and until then.
    private fun plain(line: Int) = OkHttpClient.Builder().callTimeout(70, TimeUnit.SECONDS).readTimeout(60, TimeUnit.SECONDS)
        .connectTimeout(15, TimeUnit.SECONDS).pingInterval(15, TimeUnit.SECONDS)
        .addInterceptor { chain -> quic(line)?.intercept(chain) ?: chain.proceed(chain.request()) }
        .followRedirects(false).followSslRedirects(false)
        // No pings and no time for the answer of its own: `HubLines.up`, `HubLines.uploadMs`. Idle, it is soon closed.
        .apply { if (line == HubLines.UP) pingInterval(0, TimeUnit.SECONDS).readTimeout(0, TimeUnit.SECONDS).writeTimeout(60, TimeUnit.SECONDS) }.build()
    /** Not for a minute after a tap on "Offline": should Cronet be what does not get through, OkHttp may. */
    private fun quic(line: Int) = if (lines.renewedWithin(60_000)) null else Quic.interceptor(minOf(line, 1))
    override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult {
        // A request wrapped in Oblivious HTTP (the core's `use_hub`): its connection and the request inside, for this
        // app only, never sent; the status inside comes by `opened`.
        val line = headers.firstOrNull { it.name == "yo-ohttp-line" }?.value
        val inner = headers.firstOrNull { it.name == "yo-ohttp-inner" }?.value
        val attestation = path == "/v1/attest" || path == "/v1/attest/challenge"
        // Status's Privacy Relay: discovery, admin and ticket transfers go direct either way, so only the routes
        // OHTTP serves count, help among them.
        if (inner != null) viaOhttp.value = true
        else if (path.startsWith("/v1/") && !path.startsWith("/v1/ohttp") && !path.startsWith("/v1/blobs/t/") &&
            !path.startsWith("/v1/admin")) viaOhttp.value = false
        if (stopped.get()) return HttpResult(426u, byteArrayOf(), null, emptyList())
        var traced: Int? = null
        val started = System.nanoTime()
        var look: HubLines.Look? = null
        var watch: Unanswered.Watch? = null
        var rising: Unanswered.Upload? = null
        var rises: UploadBody? = null
        val way = UploadRace.current.get()
        val own = way?.lines
        return try {
            require(path.startsWith("/") && !path.startsWith("//"))
            val asked = inner?.split(' ', limit = 2)?.takeIf { it.size == 2 } ?: listOf(method, path)
            val upload = HubLines.upload(method, path)
            // Beside another: at the hub's shared name, where it just answered.
            val to = if (own == null) headers else headers.filterNot { it.name.equals("oy-relay-host", true) }
            val request = HubLines.mark(hubRequest(Hub.url, method, path, to, body, YO_APP_WIRE), asked[0], asked[1], lines.began())
                .apply { if (own != null) { if (upload) method(method, way.race.Trial(body, null)) else way.race.handed.addAndGet(body.size.toLong()) }
                    else if (upload) method(method, UploadBody(body).also { rises = it }) }.build()
            look = request.tag(HubLines.Look::class.java)
            val (signed, anonymous) = if (own != null) own.signed to own.anonymous else lines.signed to lines.anonymous
            val identified = headers.any { it.name.equals("yo-device", true) }
            val hidden = if (line == null) !identified && anonymousRequest(method, path) else line == "anonymous"
            val client = if (!hidden) signed else if (upload && own == null) lines.up else anonymous
            val kind = listOfNotNull(if (hidden) "anon" else "signed", inner?.let { "ohttp" }).joinToString(",")
            traced = asked.let { (m, p) -> HubTrail.started?.invoke(m, p, kind) }
            val call = client.newCall(request)
            if (upload) call.timeout().timeout(HubLines.uploadMs(body.size), TimeUnit.MILLISECONDS)
            val node = request.url.host != Hub.url.toHttpUrl().host
            way?.call = call
            if (own == null && HubLines.due(asked[0], asked[1], body.size)) watch = unanswered.Watch(call, client, node)
            if (upload && own == null)
                rising = unanswered.Upload(call, client, node, race = way?.race, shares = anonymous.takeIf { quic(HubLines.UP) != null }, sent = ::left)
            call.execute().use { response ->
                watch?.end(); rising?.end()
                if (Lat.on) Lat.mark("http ${inner ?: "$method $path"}".substringBefore('?').take(29) + " ${response.protocol} ${response.code} ${(System.nanoTime() - started) / 1_000_000}ms")
                if (!attestation) {
                    if (response.code == 426) { stopped.set(true); unsupported() }
                    // Refused beside the first ("later", from a hub that takes one at a time): that one goes on.
                    reached(true, started); if (inner == null && own == null) Problems.answered(response.code)
                }
                val input = response.body
                require(input.contentLength() <= MAX_ANSWER) { "Answer too large" }
                val bytes = input.byteStream().use { stream ->
                    val output = java.io.ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val n = stream.read(buffer)
                        if (n < 0) break
                        require(output.size() + n <= MAX_ANSWER) { "Answer too large" }
                        output.write(buffer, 0, n)
                    }
                    output.toByteArray()
                }
                // Ended once the answer is read whole: a body that stalls stays "under way".
                traced?.let { HubTrail.ended?.invoke(it, "${response.code}") }
                traced = null
                HttpResult(response.code.toUShort(), bytes, null, response.headers.map { (name, value) -> Header(name, value) })
            }
        } catch (e: Exception) {
            traced?.let { HubTrail.ended?.invoke(it, e.javaClass.simpleName) } ?: HubTrail.note?.invoke("request failed: ${e.javaClass.simpleName}")
            // Ended by this app for new connections, or by Android as Yo left the front: that says nothing about the hub
            // or the nearest node.
            if (look != null && inner != null && lines.excused(look, kept())) return HttpResult(HubLines.CUT, byteArrayOf(), null, emptyList())
            // The other upload of the same photo is there, or this one was beside it: no word on the connection either.
            if (way?.over == true) return HttpResult(HubLines.CUT, byteArrayOf(), null, emptyList())
            if (own != null) return HttpResult(0u, byteArrayOf(), unreachable, emptyList())
            // TLS refused the hub's certificate for its dates: the phone's clock is off (the core's `clock:`), not the
            // connection: it must not say "Offline".
            val dates = refusedForDates(e)
            if (!attestation) { if (dates) clockOff(started) else reached(false, started) }
            HttpResult(0u, byteArrayOf(), if (dates) "clock: $unreachable" else unreachable, emptyList())
        } finally { watch?.end(); rising?.end(); rises?.end(); way?.call = null }
    }
    override fun opened(method: String, path: String, status: UShort) {
        if (path == "/v1/attest" || path == "/v1/attest/challenge") return
        if (status.toInt() == 426) { stopped.set(true); unsupported() }
        if (UploadRace.current.get()?.second != true) Problems.answered(status.toInt())
    }
    /** Connections from before a suspension or on another network: dropped, so the next request opens a fresh one at
     *  once instead of waiting on a dead socket. Off the main thread (it calls from `onStart`): closing a TLS socket
     *  writes to it, which Android refuses there (NetworkOnMainThreadException, rethrown by OkHttp: a crash). [now]:
     *  done before returning, for a caller off the main thread whose next request must not take an old one. */
    fun forgetConnections(now: Boolean = false) {
        HubTrail.note?.invoke("connections dropped")
        if (now) runCatching { lines.forget() } else offMain { lines.forget() }
    }
    /** Yo in front or not. Coming there: the look from before ends (`HubLines.opened`); asked anew at once by [ready].
     *  [welcome]: nobody is signed in, so no look finds out that the connections died meanwhile: all new, Cronet's too. */
    fun foreground(on: Boolean, welcome: Boolean = false, ready: () -> Unit = {}) {
        val back = on && !lines.front
        lines.inFront(on)
        if (back) { if (welcome) lines.changed(ready) else lines.opened(ready) }
    }
    /** Nothing came for a sign-up ([SignUpLine]): what starts after this goes on new connections, as after a tap on
     *  "Offline" OkHttp's for a minute. */
    fun renew() { if (lines.renew()) HubTrail.note?.invoke("connections replaced: sign-up") }
    /** Another network (`HubLines.changed`). */
    fun networkChanged(ready: () -> Unit) { HubTrail.note?.invoke("connections replaced"); lines.changed(ready) }
    /** No network (`HubLines.lost`). */
    fun networkLost() = lines.lost()
    /** "Offline" tapped (`HubLines.renew`): new connections, then [ready], then the inbox's look from before ends. */
    fun reconnect(ready: () -> Unit) = offMain { if (lines.renew(ready)) HubTrail.note?.invoke("reconnect: tapped") }
    /** An account-free GET of the app's own (the hub's `.well-known` files) on the anonymous line's warm connection:
     *  its status and text, never a connection of its own. Blocking: off the main thread. */
    fun publicGet(path: String, seconds: Long): Pair<Int, String> {
        require(path.startsWith("/") && !path.startsWith("//"))
        val client = lines.anonymous.newBuilder().callTimeout(seconds, TimeUnit.SECONDS).build()
        val request = Request.Builder().url(Hub.url.trimEnd('/') + path).header("Yo-App", YO_APP_WIRE).build()
        return client.newCall(request).execute().use { it.code to it.body.string() }
    }
    fun close() = offMain { lines.close() }
    private fun offMain(work: () -> Unit) { thread(name = "yo-connections") { runCatching(work) } }
    companion object {
        const val MAX_ANSWER = 11 * 1024 * 1024
        /** The last YoIP request went inside Oblivious HTTP (spec 4.1); null before any. */
        val viaOhttp = kotlinx.coroutines.flow.MutableStateFlow<Boolean?>(null)
    }
}

/** The hub's `.well-known` files for a question the core asks (`hubGroupSize`), each answer within [seconds]: a sheet
 *  waits for it, and no answer is no "Offline". */
internal class PublicTransport(private val seconds: Long, private val get: (String, Long) -> Pair<Int, String>) : HttpTransport {
    override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult = try {
        require(method == "GET" && path.startsWith("/.well-known/"))
        val (status, text) = get(path, seconds)
        HttpResult(status.toUShort(), text.toByteArray(), null, emptyList())
    } catch (e: Exception) {
        HttpResult(0u, byteArrayOf(), e.javaClass.simpleName, emptyList())
    }
    override fun opened(method: String, path: String, status: UShort) {}
}

/** One `.well-known` answer already fetched, handed to the core (`vaultMode`, `hubGroupSend`) without a second request. */
internal class AnsweredTransport(private val status: Int, private val text: String) : HttpTransport {
    override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult =
        HttpResult(status.toUShort(), text.toByteArray(), null, emptyList())
    override fun opened(method: String, path: String, status: UShort) {}
}

/** The request as it goes on the wire: the app's own hints (`yo-ohttp-line`, `yo-ohttp-inner`) never sent, and `Yo-App`
 *  ([app]) only where the hub reads it outside: a direct request (discovery, a development hub) names it; a
 *  wrapped one (`/v1/ohttp`) names it only inside (YoIP 4.1), and a ticket transfer carries the one sealed in its
 *  ticket (OyIP 4.1), so the TLS proxy sees neither's app and version. */
internal fun hubRequest(base: String, method: String, path: String, headers: List<Header>, body: ByteArray, app: String): Request.Builder {
    val request = Request.Builder().url(relayBase(base, path, headers) + path)
    headers.forEach { if (it.name !in HINTS) request.header(it.name, it.value) }
    if (namesAppOutside(path)) request.header("Yo-App", app) else request.removeHeader("Yo-App")
    return request.method(method, if (method == "GET" || method == "HEAD") null else body.toRequestBody())
}

/** The core's hints on a request, for this app only and never sent: the wrapped request's line and inner request, and
 *  the nearest node's relay host. */
private val HINTS = setOf("yo-ohttp-line", "yo-ohttp-inner", "oy-relay-host")

/** The base URL a request goes to: the hub's; the nearest node's relay host from the core (`oy-relay-host`, Oy spec
 *  4.1 Relay) instead only for an OHTTP post or a ticket transfer, everything else the hub's whatever the core says. */
internal fun relayBase(base: String, path: String, headers: List<Header>): String {
    val relay = headers.firstOrNull { it.name == "oy-relay-host" }?.value ?: return base
    if (namesAppOutside(path)) return base
    return runCatching { base.toHttpUrl().newBuilder().host(relay).build().toString().trimEnd('/') }.getOrDefault(base)
}

/** Whether a request names `Yo-App` on itself (`hubRequest`): not a wrapped one, nor a ticket transfer. */
internal fun namesAppOutside(path: String): Boolean {
    val route = path.substringBefore('?')
    return route != "/v1/ohttp" && !route.startsWith("/v1/blobs/t/")
}

/** A certificate refused for its dates anywhere in [e]'s causes (Conscrypt: an SSLHandshakeException over a
 *  CertificateException over a CertPathValidatorException over the expired or not yet valid certificate's exception). */
internal fun refusedForDates(e: Throwable) = generateSequence(e) { it.cause }.take(16).any {
    it is java.security.cert.CertificateExpiredException || it is java.security.cert.CertificateNotYetValidException ||
        (it is java.security.cert.CertPathValidatorException &&
            (it.reason == java.security.cert.CertPathValidatorException.BasicReason.EXPIRED ||
                it.reason == java.security.cert.CertPathValidatorException.BasicReason.NOT_YET_VALID))
}

/** Yo-App on the wire (OyIP 4.1, YoIP 4.1): the app `yo`, the build and, for a release, its version with the install
 *  source as SemVer build metadata ("yo/android/202611241344 1.0.3+play", "+fdroid", "+github"). A build without a
 *  version sends none. `app` is "android/BUILD", as crash reports name it. */
internal fun yoAppWire(app: String, version: String, source: String): String {
    val named = "yo/$app"
    if (version.isEmpty()) return named
    val tagged = if (source.isNotEmpty() && version.length + 1 + source.length <= 32) "$version+$source" else version
    return "$named $tagged"
}

internal val YO_APP_WIRE = yoAppWire(BuildConfig.YO_APP, BuildConfig.YO_VERSION, BuildConfig.SOURCE)
