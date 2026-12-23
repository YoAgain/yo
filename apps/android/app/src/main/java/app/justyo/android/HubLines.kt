package app.justyo.android

import java.util.concurrent.TimeUnit
import okhttp3.OkHttpClient
import okhttp3.Request

/** The hub's two lines, each with connections of its own: anonymous deliveries must carry no connection history from
 *  identified requests (spec 1). [make] builds one line's client (0 signed, 1 anonymous). */
internal class HubLines(private val clock: () -> Long = System::nanoTime, private val make: (Int) -> OkHttpClient) {
    private class Pair(val signed: OkHttpClient, val anonymous: OkHttpClient) { val all get() = listOf(signed, anonymous) }
    @Volatile private var now = fresh()
    @Volatile private var renewed: Long? = null
    val signed get() = now.signed
    val anonymous get() = now.anonymous
    private fun fresh() = Pair(make(0), make(1))

    /** Whether the lines were made anew less than [ms] ago. */
    fun renewedWithin(ms: Long) = renewed?.let { clock() - it < TimeUnit.MILLISECONDS.toNanos(ms) } ?: false

    /** "Offline" tapped: whatever starts now goes on new connections, never on one from before that is in use and may be
     *  dead ([forget] leaves those). The inbox's look from before ends ([Look]; what it would have brought stays at the
     *  hub); a request that sends goes on where it is, so none is cut off halfway. [ready] runs between the two: what
     *  waits to ask again. False, and nothing done, for a tap less than 3 s after the last: the look it began goes on. */
    @Synchronized fun renew(ready: () -> Unit = {}): Boolean {
        if (renewedWithin(AGAIN_MS)) return false
        val old = now
        now = fresh(); renewed = clock()
        ready()
        old.all.forEach { line ->
            line.dispatcher.runningCalls().filter { it.request().tag(Look::class.java) != null }.forEach { it.cancel() }
            line.connectionPool.evictAll()
        }
        return true
    }
    /** The connections nobody uses are closed. */
    fun forget() = now.all.forEach { it.connectionPool.evictAll() }
    fun close() = now.all.forEach { it.dispatcher.cancelAll(); it.connectionPool.evictAll() }

    /** On a request that only looks into the inbox. */
    object Look
    companion object {
        const val AGAIN_MS = 3_000L
        /** Whether a request (method, path; the one inside an OHTTP post) only looks into the inbox. */
        fun looks(method: String, path: String) = method == "GET" && path.substringBefore('?') == "/v1/inbox"
        fun mark(request: Request.Builder, method: String, path: String) =
            if (looks(method, path)) request.tag(Look::class.java, Look) else request
    }
}
