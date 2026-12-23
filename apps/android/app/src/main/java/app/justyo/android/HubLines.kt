package app.justyo.android

import java.util.concurrent.TimeUnit
import okhttp3.Call
import okhttp3.ConnectionPool
import okhttp3.Dispatcher
import okhttp3.OkHttpClient
import okhttp3.Request

/** The hub's two lines, each with connections of its own: anonymous deliveries must carry no connection history from
 *  identified requests (spec 1). [make] builds one line's client (0 signed, 1 anonymous). The one place that gives up
 *  connections in use: a tap on "Offline" ([renew]), another network or a return after a while ([changed]), no network
 *  ([lost]); [others] gives up those not OkHttp's (Cronet's). [off] runs what may write to a socket off the main thread. */
internal class HubLines(
    private val clock: () -> Long = System::nanoTime,
    private val others: () -> Unit = {},
    private val off: (() -> Unit) -> Unit = { it() },
    make: (Int) -> OkHttpClient,
) {
    private class Pair(val signed: OkHttpClient, val anonymous: OkHttpClient) { val all get() = listOf(signed, anonymous) }
    @Volatile private var now = Pair(make(0), make(1))
    @Volatile private var renewed: Long? = null
    val signed get() = now.signed
    val anonymous get() = now.anonymous
    /** The same client without its connections: its TLS setup is kept, so this is quick enough for the main thread. */
    private fun fresh(line: OkHttpClient) = line.newBuilder().connectionPool(ConnectionPool()).dispatcher(Dispatcher()).build()

    /** Whatever starts once this returns goes on new connections; then [ready]; then what [ends] says of the requests
     *  under way ends, and the old connections nobody uses are closed. */
    @Synchronized private fun replace(ready: () -> Unit, ends: (Call) -> Boolean) {
        val old = before + now.all
        now = Pair(fresh(now.signed), fresh(now.anonymous))
        before = old.filter { it.dispatcher.runningCallsCount() > 0 }
        others()
        ready()
        off { old.forEach { line ->
            line.dispatcher.runningCalls().filter(ends).forEach { it.cancel() }
            line.connectionPool.evictAll()
        } }
    }
    /** Those from before with a request still under way. */
    private var before = emptyList<OkHttpClient>()
    private fun looks(call: Call) = call.request().tag(Look::class.java)?.also { it.cut = true } != null

    /** Whether the lines were made anew less than [ms] ago. */
    fun renewedWithin(ms: Long) = renewed?.let { clock() - it < TimeUnit.MILLISECONDS.toNanos(ms) } ?: false

    /** "Offline" tapped: whatever starts now goes on new connections, never on one from before that is in use and may be
     *  dead ([forget] leaves those). The inbox's look from before ends ([Look]; what it would have brought stays at the
     *  hub); a request that sends goes on where it is, so none is cut off halfway. [ready] runs between the two: what
     *  waits to ask again. False, and nothing done, for a tap less than 3 s after the last: the look it began goes on. */
    @Synchronized fun renew(ready: () -> Unit = {}): Boolean {
        if (renewedWithin(AGAIN_MS)) return false
        renewed = clock()
        replace(ready, ::looks)
        return true
    }
    /** Another network, or in front again after a while: the connections from before may be dead without a word. As
     *  [renew], a request that sends goes on where it is. */
    fun changed(ready: () -> Unit) = replace(ready, ::looks)
    /** No network, and no other took over: no answer can come any more. All that is under way ends now, sends too (asked
     *  again under the same ids), and nothing begun offline takes a connection from before, where it would wait for its
     *  read timeout (60 s) also once the network is back. */
    fun lost() = replace({}) { true }
    /** The connections nobody uses are closed. */
    fun forget() = now.all.forEach { it.connectionPool.evictAll() }
    fun close() = now.all.forEach { it.dispatcher.cancelAll(); it.connectionPool.evictAll() }

    /** On a request that only looks into the inbox. [cut]: ended here for new connections, not by the network. */
    class Look { @Volatile var cut = false }
    companion object {
        const val AGAIN_MS = 3_000L
        /** What the core is told of a wrapped look that was [Look.cut]: a failure and asked anew, but not the nearest
         *  node's, which it leaves for five minutes after a lost connection (Oy's `relay::judged`). */
        const val CUT: UShort = 408u
        /** Whether a request (method, path; the one inside an OHTTP post) only looks into the inbox. */
        fun looks(method: String, path: String) = method == "GET" && path.substringBefore('?') == "/v1/inbox"
        fun mark(request: Request.Builder, method: String, path: String) =
            if (looks(method, path)) request.tag(Look::class.java, Look()) else request
    }
}
