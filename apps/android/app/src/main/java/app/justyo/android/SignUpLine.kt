package app.justyo.android

import java.util.Locale
import java.util.concurrent.ExecutionException
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.concurrent.thread
import uniffi.oy.Header
import uniffi.oy.HttpResult
import uniffi.oy.HttpTransport

/** The way to the hub for the name field, and for a new account until it is there ([done]): nobody waits longer than
 *  [all] ms without an answer. A connection from before may be dead without a word, and each name typed waited on it for
 *  its whole time (70 s) until Yo was opened anew: without an answer for [first] ms the connections are made anew
 *  ([renew]: OkHttp's, not QUIC) and what is asked next goes there. The core wraps and asks it again (a registration under
 *  the key it saved, so it stays one account); after [all] ms it is told to stop. An answer begins the time again.
 *
 *  A request that is given up is left to itself, not ended: on a slow network its connection is there for the next try. */
internal class SignUpLine(
    private val hub: HttpTransport,
    private val step: String,
    private val first: Long = 8_000,
    private val all: Long = 15_000,
    private val slowest: Long = SLOWEST,
    private val clock: () -> Long = System::nanoTime,
    private val renew: () -> Unit,
    /** Nothing came in the whole time: how it went, without the name. */
    private val gaveUp: (String) -> Unit = {},
) : HttpTransport by hub {
    private var since = clock()
    /** The oldest request nothing has come after. */
    private var silent: Long? = null
    private var renewed: Long? = null
    private var retried = false
    private var over = false
    private var ended = false
    private val tries = mutableListOf<String>()

    private fun ms(from: Long, to: Long = clock()) = TimeUnit.NANOSECONDS.toMillis(to - from)
    private fun fresh() = renewed?.let { ms(it) < FRESH_MS } ?: false

    /** The person asks: a name typed, Sign Up tapped. */
    @Synchronized fun start() { since = clock(); retried = false; over = false; tries.clear() }
    /** Signed up: the client made on this line is not held to these times. */
    @Synchronized fun done() { ended = true }
    /** Whether a check without an answer is to be made once more by itself. */
    @Synchronized fun again(): Boolean = (!retried && ms(since) < all).also { if (it) { retried = true; anew() } }

    private fun anew() {
        if (fresh()) return
        renewed = clock(); silent = null
        renew()
    }

    override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult {
        val asked = headers.firstOrNull { it.name == "yo-ohttp-inner" }?.value ?: "$method $path"
        // The device check has its own time and holds up nobody; but its silence tells of the connection.
        val beside = asked.substringBefore('?').endsWith("/v1/attest/challenge")
        val began = clock()
        // A slow line takes its time for a large body (a registration's 56 kB); not the first try, the line may be dead.
        val more = body.size * 1_000L / slowest
        val within = synchronized(this) {
            if (ended) return hub.request(method, path, headers, body)
            val left = all - ms(since) + more
            if (!beside && left <= 0) return stop()
            if (!beside && silent?.let { ms(it) >= first } == true) anew()
            val waited = silent?.let { ms(it) } ?: 0
            if (silent == null) silent = began
            if (beside) null else if (fresh()) left else (first - waited).coerceAtLeast(first / 8).coerceAtMost(left)
        }
        val answer = if (within == null) hub.request(method, path, headers, body) else inTime(within) { hub.request(method, path, headers, body) }
        synchronized(this) {
            if (answer.status.toInt() != 0) { silent = null; since = clock(); return answer }
            if (beside) return answer
            val took = ms(began)
            tries += "${if (fresh()) "new" else "kept"} connection ${"%.1f".format(Locale.ROOT, took / 1000.0)} s"
            // Yo stood still meanwhile (in the background): that time does not count.
            if (took > within!! + STILL_MS) since = clock()
            if (ms(since) >= all + more) return stop()
            anew()
            return answer
        }
    }

    /** `cut:`: the core does not ask again. */
    private fun stop(): HttpResult {
        if (!over) { over = true; gaveUp("$step: no answer in ${ms(since) / 1000} s (${tries.joinToString()})") }
        return HttpResult(0u, byteArrayOf(), "cut: no answer in time", emptyList())
    }

    /** What OkHttp's own times do not end: a name server that says nothing. */
    private fun inTime(ms: Long, ask: () -> HttpResult): HttpResult {
        val answer = FutureTask(ask)
        thread(name = "yo-sign-up", isDaemon = true) { answer.run() }
        return try { answer.get(ms, TimeUnit.MILLISECONDS) }
        catch (_: TimeoutException) { HttpResult(0u, byteArrayOf(), "no answer in time", emptyList()) }
        catch (e: ExecutionException) { throw e.cause ?: e }
    }

    private companion object {
        /** New connections are not made anew so soon, and QUIC stays off as long (`HubTransport.quic`). */
        const val FRESH_MS = 55_000L
        const val STILL_MS = 3_000L
    }
}
