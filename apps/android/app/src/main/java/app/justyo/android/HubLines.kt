package app.justyo.android

import java.util.concurrent.TimeUnit
import okhttp3.Call
import okhttp3.ConnectionPool
import okhttp3.Dispatcher
import okhttp3.OkHttpClient
import okhttp3.Request

/** The hub's two lines, each with connections of its own: anonymous deliveries must carry no connection history from
 *  identified requests (spec 1). [make] builds one line's client (0 signed, 1 anonymous, [UP] a photo's or video's way up, anonymous too). The one place that gives up
 *  connections in use: a tap on "Offline" ([renew]), another network ([changed]), no network ([lost]), dead without a
 *  word ([dead], found by [Unanswered]); [others] gives up those not OkHttp's (Cronet's). [off] runs what may write to a socket off the main thread. */
internal class HubLines(
    private val clock: () -> Long = System::nanoTime,
    private val others: () -> Unit = {},
    private val off: (() -> Unit) -> Unit = { it() },
    make: (Int) -> OkHttpClient,
) {
    private class Pair(val signed: OkHttpClient, val anonymous: OkHttpClient, val up: OkHttpClient) { val all get() = listOf(signed, anonymous, up) }
    @Volatile private var now = Pair(make(0), make(1), make(UP))
    @Volatile private var renewed: Long? = null
    val signed get() = now.signed
    val anonymous get() = now.anonymous
    /** A photo or video goes up on a connection of its own: a Yo beside it does not wait in the phone's buffer behind it,
     *  and nothing pings there, whose answer would wait the same way and end an upload that lives. */
    val up get() = now.up
    /** The same client without its connections: its TLS setup is kept, so this is quick enough for the main thread. */
    private fun fresh(line: OkHttpClient) = line.newBuilder().connectionPool(ConnectionPool()).dispatcher(Dispatcher()).build()

    /** Whatever starts once this returns goes on new connections; then [ready]; then what [ends] says of the requests
     *  under way ends, and the old connections nobody uses are closed. */
    @Synchronized private fun replace(ready: () -> Unit, ends: (Call) -> Boolean) {
        val old = before + now.all
        now = Pair(fresh(now.signed), fresh(now.anonymous), fresh(now.up))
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
    /** Another network. As [renew], a request that sends goes on where it is. */
    fun changed(ready: () -> Unit) = replace(ready, ::looks)
    /** No network, and no other took over: no answer can come any more. All that is under way ends now, sends too (asked
     *  again under the same ids), and nothing begun offline takes a connection from before, where it would wait for its
     *  read timeout (60 s) also once the network is back. */
    fun lost() = replace({}) { true }
    /** The hub answers, but not [call] on [line]: that ends, and the looks at its host, whose own silence says nothing. They count
     *  as lost, not as [Look.cut]: the nearest node may be what is silent, and the core leaves it only for a lost request
     *  (Oy's `relay::judged`); what is asked again then goes to the hub's shared name, where it just answered. All else goes
     *  on, and has a look of its own ([Unanswered]). New connections, unless there are some since. */
    @Synchronized fun dead(call: Call, line: OkHttpClient, node: Boolean, ready: () -> Unit) {
        val ends = { other: Call -> other === call || other.request().let { it.tag(Look::class.java) != null && it.url.host == call.request().url.host } }
        if (current(line) && rest() == 0L) { gone = clock(); replace(ready, ends) }
        else {
            // On both lines: the inbox waits on the signed one. Only an old connection to the shared name leaves the new ones be.
            val there = if (node || current(line)) before + now.all else before + line
            off { there.distinct().forEach { it.dispatcher.runningCalls().filter(ends).forEach { call -> call.cancel() } }; ready() }
        }
    }
    @Volatile private var gone: Long? = null
    /** Whether requests that start now go on [line]. */
    fun current(line: OkHttpClient) = now.all.any { it === line }
    /** How long until connections may be given up as [dead] again, in ms: a hub that is only slow is not asked all twice. */
    fun rest() = gone?.let { (REST_MS - TimeUnit.NANOSECONDS.toMillis(clock() - it)).coerceAtLeast(0) } ?: 0L
    /** In front again: the look from before, which may wait on a dead connection for its whole time, ends and is asked
     *  anew with an answer due at once, so [Unanswered] sees it. */
    fun opened(ready: () -> Unit) {
        // Those there now: what the return itself asks right after this is not ended.
        val looks = now.all.flatMap { it.dispatcher.runningCalls().filter(::looks) }
        off { looks.forEach { it.cancel() }; forget(); ready() }
    }
    /** A client with a connection of its own, OkHttp's: to ask whether the hub is there. */
    fun apart(ms: Long): OkHttpClient = fresh(now.anonymous).newBuilder().apply { interceptors().clear() }
        .callTimeout(ms, TimeUnit.MILLISECONDS).build()
    /** Connections of its own for an upload beside one that hangs ([UploadRace]), OkHttp's. */
    fun beside(): UploadRace.Lines = now.let { UploadRace.Lines(own(it.signed), own(it.up)) }
    private fun own(line: OkHttpClient) = fresh(line).newBuilder().apply { interceptors().clear() }.build()
    /** The connections nobody uses are closed. */
    fun forget() = now.all.forEach { it.connectionPool.evictAll() }
    fun close() = now.all.forEach { it.dispatcher.cancelAll(); it.connectionPool.evictAll() }

    /** Yo in front ([inFront]). */
    @Volatile var front = false
        private set
    /** How often it left the front. */
    @Volatile private var leaves = 0
    @Synchronized fun inFront(on: Boolean) { if (front && !on) leaves++; front = on }
    /** What a look beginning now remembers: [leaves], or null when Yo is not in front. */
    @Synchronized fun began(): Int? = if (front) leaves else null
    /** Whether a failed look says nothing about its node: ended here ([Look.cut]), or begun in front and lost once Yo had
     *  left it, where Android closes the app's connections within seconds: that made the healthy nearest node rest. One
     *  begun in the background (after a push) says what it says, and so does each while the connection is kept ([kept]). */
    fun excused(look: Look, kept: Boolean) = look.cut || (!kept && look.began != null && look.began != leaves)

    /** On a request that only looks into the inbox. [cut]: ended here for new connections, not by the network. [began]:
     *  [HubLines.began] as it started. */
    class Look(val began: Int? = null) { @Volatile var cut = false }
    companion object {
        private val READS = listOf("/v1/devices", "/v1/storage", "/v1/vault", "/v1/username/")
        /** What may be asked twice: a delivery (it keeps its number), a lookup, a plain read. */
        private fun again(method: String, path: String) = when (method) {
            "POST" -> path.startsWith("/v1/inbox/") || path == "/v1/group-send" || path == "/v1/lookup"
            "GET" -> path.substringBefore('?').let { p -> READS.any(p::startsWith) }
            else -> false
        }
        /** A photo's or video's way up: a ticket's blob. Put twice, the hub keeps the one it has (409). */
        fun upload(method: String, path: String) = method == "PUT" && path.startsWith("/v1/blobs/t/")
        /** Whether an answer is due at once, and it may be asked twice: a small one, and never the inbox's long wait. */
        fun due(method: String, path: String, size: Int) =
            size <= 65_536 && if (looks(method, path)) !waits.containsMatchIn(path) else again(method, path)
        private val waits = Regex("[?&]wait=[1-9]")
        const val UP = 2
        /** The most an upload may take: twice its time at 0.5 Mbit/s and a minute, never longer than the hub takes one
         *  (five minutes). What ends one before is silence ([Unanswered.Upload]). */
        fun uploadMs(size: Int) = (60_000L + size * 1_000L / 31_250).coerceIn(70_000L, 300_000L)
        const val REST_MS = 30_000L
        const val AGAIN_MS = 3_000L
        /** What the core is told of a wrapped look that was [excused]: a failure and asked anew, but not the nearest
         *  node's, which it leaves (10 s at first, up to five minutes) after a lost connection (Oy's `relay::judged`). */
        const val CUT: UShort = 408u
        /** Whether a request (method, path; the one inside an OHTTP post) only looks into the inbox. */
        fun looks(method: String, path: String) = method == "GET" && path.substringBefore('?') == "/v1/inbox"
        fun mark(request: Request.Builder, method: String, path: String, began: Int? = null) =
            if (looks(method, path)) request.tag(Look::class.java, Look(began)) else request
    }
}

/** Each request in front whose answer is due ([HubLines.due]) and that has none after [ms]: the hub is asked at its shared
 *  name, on a connection of its own ([there]). It answers there: this request's connection or its node is dead without a
 *  word ([HubLines.dead]). It does not: the network, nothing is done, and it is asked again later. */
internal class Unanswered(
    private val lines: HubLines, private val ms: Long = 5_000, private val clock: () -> Long = System::nanoTime,
    private val front: () -> Boolean, private val there: () -> Boolean, private val ready: () -> Unit,
    /** New connections on which the hub just answered quickly; null when it did not. */
    private val beside: () -> UploadRace.Lines? = { null },
    /** The bytes that really left the phone ([Upload]); asked for a Yo while one is on its way up. */
    private val sent: () -> Long = { -1 },
) {
    private val rising = java.util.concurrent.ConcurrentHashMap.newKeySet<Upload>()
    // One thread: one question at a time.
    private val timer = java.util.concurrent.ScheduledThreadPoolExecutor(1) { Thread(it, "yo-unanswered").apply { isDaemon = true } }
        .apply { removeOnCancelPolicy = true }
    private var asked: kotlin.Pair<Long, Boolean>? = null
    /** Those silent together are one question. */
    private fun answers(): Boolean {
        asked?.let { (at, was) -> if (clock() - at < TimeUnit.MILLISECONDS.toNanos(SAME_MS)) return was }
        return there().also { asked = clock() to it }
    }
    /** [node]: it goes to the nearest node, which the core leaves once it is lost. */
    inner class Watch(private val call: Call, private val line: OkHttpClient, private val node: Boolean) {
        @Volatile private var over = false
        private var had = sent()
        @Volatile private var next = later(ms)
        private fun later(ms: Long) = timer.schedule({ runCatching { look() } }, ms, TimeUnit.MILLISECONDS)
        private fun look() {
            if (over || call.isCanceled() || !front()) return
            // On connections made for this just now, the hub itself may be slow.
            val rest = if (node || !lines.current(line)) 0 else lines.rest()
            if (rest > 0) { next = later(rest); return }
            // Behind a photo on the same connection whose bytes still leave, on a slow line: it only waits its turn. With
            // another upload elsewhere nobody knows whose bytes left: then the hub is asked.
            val now = sent(); val moves = had >= 0 && now - had >= QUIET && rising.isNotEmpty() && rising.all { it.fills(line, node) }
            had = now
            if (moves || !answers()) { if (!over) next = later(ms) }
            else if (!over) lines.dead(call, line, node, ready)
        }
        /** Something came, or it failed. */
        fun end() { over = true; next.cancel(false) }
    }
    companion object { const val SAME_MS = 3_000L }

    /** An upload in front with nothing on its way any more and no answer: at a silent node or on a dead connection it
     *  hung for its whole time (70 s). What tells it from a slow one is [sent], the bytes that really left the phone
     *  (Android's count for this app), not those the app handed over: a slow line has them wait in the phone's own
     *  buffer, for minutes too. Less than [QUIET] in all for [quietMs] (at the nearest node; twice that at the hub's
     *  shared name, which may only take its time), and the hub answers when asked apart, and still nothing for
     *  [againMs] (a network just back sends on by itself): lost, as [HubLines.dead]. It goes again as after any lost
     *  connection. Anything else on its way only puts that off.
     *
     *  What left may still be on its way, in a buffer a slow line empties: as silent as a dead one until the hub has it
     *  all. So silence only counts beyond the time the slowest line meant to work needs for that ([onItsWay]).
     *
     *  The same goes up beside it, once ([race]), when next to nothing left and the hub answers quickly on new
     *  connections: back in front, where the connection from before is most likely dead, after [raceMs]; else after twice
     *  that and what may be on its way. While that one runs nothing is given up here.
     *
     *  Silent beyond the time after which it would be lost here, and still there (Yo not in front, no hub to ask, the
     *  second hangs too): others may have its place ([UploadRace.silent]). Not sooner: what leaves of theirs hides its silence. */
    inner class Upload(
        private val call: Call, private val line: OkHttpClient, private val node: Boolean,
        private val quietMs: Long = 10_000, private val againMs: Long = 3_000,
        private val race: UploadRace? = null, private val raceMs: Long = 5_000,
        /** The line whose connections it goes on too (Cronet's); null on its own. */
        private val shares: OkHttpClient? = null, private val sent: () -> Long,
    ) {
        @Volatile private var over = false
        init { rising.add(this) }
        /** What leaves is its own and on the connection of a request on [line]: not beside it, where the second has its own. */
        fun fills(line: OkHttpClient, node: Boolean) = shares === line && node == this.node && race?.under != true
        /** When looked, and what had left by then. */
        private val looks = ArrayDeque(listOf(clock() to sent()))
        @Volatile private var next = later(raceMs / 5)
        /** When the hub may be asked for [race] again, and what had left as the second began. */
        private var ask = 0L
        private var before = 0L
        private val start = looks.first().second
        /** Since when less than [QUIET] left, whoever's, and what had left by then. */
        private var still = looks.first()
        /** What had left when Yo was last seen behind; null once it sent again in front. */
        private var away: Long? = null
        /** The time in ns for what left and may not be there yet: no more than a line's buffers hold. */
        private fun onItsWay(now: Long) = (now - start).coerceIn(0, BUFFERS) * 1_000_000_000 / SLOWEST * raceMs / 5_000
        private fun later(ms: Long) = timer.schedule({ runCatching { look() } }, ms, TimeUnit.MILLISECONDS)
        private fun done() = over || call.isCanceled()
        /** The second runs, or began now. */
        private fun raced(at: Long, now: Long): Boolean {
            val race = race ?: return false
            if (race.under) {
                if (race.trial && now - before - race.handed.get() >= UploadRace.AGAIN) race.leave()
                looks.clear(); looks.addLast(at to now)
                return true
            }
            val quiet = TimeUnit.MILLISECONDS.toNanos(raceMs).let { if (away != null) it else 2 * it + onItsWay(now) }
            val since = looks.lastOrNull { at - it.first >= quiet }
            if (race.tried || since == null || now - since.second >= SILENT || !front() || ask != 0L && at < ask) return false
            ask = at + TimeUnit.MILLISECONDS.toNanos(raceMs)
            val lines = beside() ?: return false
            before = sent()
            if (done() || before - now >= UploadRace.AGAIN) { lines.close(); return false }
            race.begin(lines)
            return true
        }
        private fun look() {
            if (done()) return
            val (at, now) = clock() to sent()
            // Not told by this Android: nothing is known, nothing is done.
            if (now < 0) return
            if (now - still.second >= QUIET) still = at to now
            else if (at - still.first >= TimeUnit.MILLISECONDS.toNanos(2 * quietMs + againMs) + onItsWay(now)) race?.silent?.complete(Unit)
            looks.addLast(at to now)
            if (!front()) away = now else if (away?.let { now - it >= SILENT } == true) away = null
            if (raced(at, now)) { next = later(raceMs / 25); return }
            val window = TimeUnit.MILLISECONDS.toNanos(if (node) quietMs else 2 * quietMs) + onItsWay(now)
            // The newest look that is a window ago stays as its beginning.
            while (looks.size > 1 && at - looks[1].first >= window) looks.removeFirst()
            val (since, had) = looks.first()
            if (!front() || at - since < window || now - had >= QUIET || !answers()) { next = later(raceMs / 5); return }
            val asked = sent()
            next = timer.schedule({ runCatching {
                if (done()) return@runCatching
                if (front() && sent() - asked < QUIET / 4) lines.dead(call, line, node, ready)
                else { looks.clear(); looks.addLast(clock() to sent()); next = later(raceMs / 5) }
            } }, againMs, TimeUnit.MILLISECONDS)
        }
        fun end() { over = true; rising.remove(this); next.cancel(false) }
    }
}

/** Bytes in [Unanswered.Upload]'s window that are none of an upload's: pings, acknowledgements, a question or two. An
 *  upload that slow (1.6 kB/s) never ends within a request's time. */
internal const val QUIET = 16_384L
/** The same in the silence before an upload goes beside it. */
internal const val SILENT = 10_000L
/** The slowest line on which silence is told from death, in bytes a second (64 kbit/s). */
internal const val SLOWEST = 8_000L
/** What such a line may hold of an upload that left the phone and is not there yet. */
internal const val BUFFERS = 128_000L
