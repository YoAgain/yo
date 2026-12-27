@file:OptIn(kotlinx.coroutines.InternalCoroutinesApi::class, kotlinx.coroutines.ExperimentalCoroutinesApi::class)

package app.justyo.android

import java.util.PriorityQueue
import kotlin.coroutines.CoroutineContext
import kotlin.random.Random
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Delay
import kotlinx.coroutines.DisposableHandle
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.ProductProblem
import uniffi.yo.ProductText
import uniffi.yo.YoEvent
import uniffi.yo.YoException

/** The app's own way of a Yo ([YoSends], [UnsentYos], [Repeater], [Sessions]) through whatever may happen, in random order:
 *  only the hub with the core's saved state, the clock, the disk and the client are stand-ins. Each tapped Yo ends once, at
 *  its friend or as "Not Sent"; none twice, none after the sign-out or for another account; with all well again none waits. */
class YoSendsTest {
    /** Time that passes at once, and whatever is ready in a random order. */
    private class Clockwork(val random: Random) : CoroutineDispatcher(), Delay {
        var now = 1_700_000_000_000L
        private val ready = ArrayList<Runnable>()
        private class Timer(val at: Long, val order: Long, val run: Runnable) { var off = false }
        private val timers = PriorityQueue<Timer>(compareBy({ it.at }, { it.order }))
        private var order = 0L
        override fun dispatch(context: CoroutineContext, block: Runnable) { ready += block }
        private fun at(ms: Long, run: Runnable) = Timer(now + ms, order++, run).also { timers += it }
        override fun scheduleResumeAfterDelay(timeMillis: Long, continuation: CancellableContinuation<Unit>) {
            at(timeMillis) { with(continuation) { resumeUndispatched(Unit) } }
        }
        override fun invokeOnTimeout(timeMillis: Long, block: Runnable, context: CoroutineContext): DisposableHandle {
            val timer = at(timeMillis, block)
            return DisposableHandle { timer.off = true }
        }
        /** All that happens in the next [ms]; [steps]: no more than that, a loop without a pause never ends. */
        fun pass(ms: Long, steps: Int = 200_000, over: () -> Boolean) {
            val end = now + ms
            var left = steps
            while (!over()) {
                check(left-- > 0) { "a loop without a pause" }
                if (ready.isNotEmpty()) { ready.removeAt(random.nextInt(ready.size)).run(); continue }
                val next = timers.peek()
                if (next == null || next.at > end) { now = end; return }
                timers.poll()
                if (!next.off) { now = maxOf(now, next.at); next.run.run() }
            }
        }
        fun forgetAll() { ready.clear(); timers.clear() }
    }

    /** Yo ended here. */
    private class Ended : Error()
    private enum class Says { Takes, Refuses, NotOnYo, Blocked, Busy, Limit }

    /** What stays over Yo's end: the disk, the core's saved state of each account, the hub. */
    private class World(val random: Random, val time: Clockwork) : Secrets {
        var network = true; var hub = Says.Takes; var full = false; var clockWrong = false; var unreadable = false; var otherFails = false
        var replaced = false
        /** What the core throws before it took anything. */
        var fails: YoException? = null
        /** The phone's clock is off by this. */
        var off = 0L
        val files = HashMap<String, ByteArray>()
        /** Which of the coming writes ends Yo; -1: none. */
        var endsIn = -1
        var dead = false
        fun mayEnd() {
            if (dead) throw Ended()
            if (endsIn >= 0 && endsIn-- == 0) { dead = true; throw Ended() }
        }
        override fun read(name: String) = files[name]
        override fun write(name: String, value: ByteArray) { mayEnd(); if (full) throw java.io.IOException("ENOSPC"); files[name] = value; mayEnd() }
        override fun delete(name: String) { mayEnd(); files.remove(name); mayEnd() }
        override fun names() = files.keys.toList()

        /** The core's state: numbers with their time, and what waits for the hub. */
        class Saved { val numbers = HashMap<String, Long>(); val outbox = ArrayList<Pair<String, String>>() }
        val cores = HashMap<Int, Saved>()
        val arrived = ArrayList<Triple<Int, String, String>>()
        /** Told why it never goes. */
        val refused = HashSet<Pair<Int, String>>()
        var asked = 0
        val trail = ArrayList<String>()
        fun note(what: String) { trail += "${time.now % 100_000_000}: $what" }
    }

    private class Core(val world: World, val account: Int) {
        var closed = false
        val saved get() = world.cores.getOrPut(account) { World.Saved() }
    }

    /** Yo since it started. */
    private class App(val world: World, val account: Int?) : YoWays<Core> {
        val failures = ArrayList<Throwable>()
        val job = SupervisorJob()
        val scope = CoroutineScope(world.time + job + CoroutineExceptionHandler { _, e -> if (e !is Ended) failures += e })
        val sessions = Sessions<Core>()
        val unsent = UnsentYos(world, clock = { world.time.now + world.off }) {}.also { it.load() }
        val sends = YoSends(sessions, unsent, scope, this, world.time)
        /** The name only: its user comes with the first that went. */
        val known = HashSet<String>()
        val banner = ArrayList<ProductProblem>()
        /** Told to go by themselves. */
        val promised = HashSet<String>()
        var standing: ProductProblem? = null
        var signedOut = false
        /** The hub said that another device has the account. */
        var tookOver = false
        init { if (account != null) { sessions.begin(Core(world, account)); sends.repeater.ask() } }

        private suspend fun core(client: Core, for0: String) {
            if (world.dead) throw Ended()
            world.asked++
            assertTrue("asked though another device has the account", !tookOver || client.closed || sessions.now == null)
            if (world.otherFails) throw IllegalStateException(for0)
            if (client.closed) throw YoException.Closed()
        }
        override suspend fun send(client: Core, target: String, number: String): List<YoEvent>? {
            if (sessions.now?.client !== client) throw NotNow()
            if (world.unreadable) throw NotNow()
            core(client, target)
            if (number in client.saved.numbers) return null
            if (world.full) throw YoException.Save("Full")
            world.fails?.let { throw it }
            // The turn at the hub: at once, slow, or on a connection that died.
            delay(if (world.network) listOf(5L, 80L, 900L, 9_000L)[world.random.nextInt(4)] else listOf(1L, 300L, 15_000L, 70_000L)[world.random.nextInt(4)])
            core(client, target)
            if (signedOut && sessions.now == null) throw YoException.Closed()
            if (world.clockWrong) throw YoException.Clock()
            if (!world.network) {
                // One with a session waits in the core, the first to somebody does not.
                if (world.random.nextInt(3) == 0) { take(client, number); client.saved.outbox += number to target; world.mayEnd(); return emptyList() }
                throw YoException.Network("no way")
            }
            if (world.replaced) { tookOver = true; throw YoException.Replaced() }
            when (world.hub) {
                Says.Refuses -> throw YoException.Refused(400u)
                Says.NotOnYo -> { world.refused += client.account to number; throw YoException.NotOnYo() }
                Says.Blocked -> { world.refused += client.account to number; throw YoException.Blocked() }
                Says.Busy -> throw YoException.Refused(503u)
                Says.Limit -> throw YoException.Refused(429u)
                Says.Takes -> {}
            }
            world.mayEnd()
            take(client, number); world.arrived += Triple(client.account, target.removePrefix("name:"), number)
            world.note("arrived $target $number")
            world.mayEnd()
            if (world.random.nextInt(4) == 0) delay(200)
            return emptyList()
        }
        /** Saved with the Yo; a new one makes the core forget those over an hour old. */
        private fun take(client: Core, number: String) {
            assertTrue("sent after the sign-out", !signedOut)
            val now = world.time.now
            client.saved.numbers.values.removeIf { now - it > 3_600_000 }
            client.saved.numbers[number] = now
        }
        override fun has(client: Core, number: String) = !client.closed && !world.unreadable && number in client.saved.numbers
        override val stopped get() = false
        override fun closed(client: Core) = client.closed
        // As the core: closed, it counts nothing.
        override fun coreGoes(client: Core) = client.saved.outbox.isNotEmpty()
        override fun coreWaits(client: Core, mine: Boolean) = !client.closed && client.saved.outbox.isNotEmpty()
        override suspend fun deliver(client: Core) {
            core(client, "deliver")
            delay(50)
            core(client, "deliver")
            if (!world.network || world.hub != Says.Takes || world.clockWrong || world.full) return
            if (world.replaced) { tookOver = true; throw YoException.Replaced() }
            val outbox = client.saved.outbox
            for ((number, target) in outbox.toList()) world.arrived += Triple(client.account, target.removePrefix("name:"), number)
            outbox.clear()
            world.mayEnd()
        }
        override suspend fun reopen(): Boolean {
            val c = sessions.now?.client ?: return false
            if (!c.closed) return true
            delay(world.random.nextLong(1, 400))
            if (world.random.nextInt(3) == 0 || sessions.now?.client !== c) return false
            sessions.reopened(Core(world, c.account)); sends.repeater.now()
            return true
        }
        override suspend fun replaced(began: Session<Core>) { if (sessions.isNow(began)) signOut() }
        suspend fun signOut() = withContext(NonCancellable) {
            world.note("signed out")
            val old = sessions.end()
            sends.repeater.stop(); sessions.clearing { unsent.clear() }
            delay(world.random.nextLong(1, 10_000)) // the hub is told first; the client is open meanwhile
            signedOut = true
            old?.closed = true
        }
        override fun first(friend: Friend) = friend.name.removePrefix("name:") !in known
        override fun friend(target: String): Friend? {
            val name = target.removePrefix("name:")
            if (name !in FRIENDS && !target.startsWith("group:")) return null
            if (target.startsWith("group:")) return Friend(key = target, name = target, color = 0, group = target.removePrefix("group:"))
            return Friend(key = name, name = "name:$name", color = 0, user = name.takeIf { it != "typed" || it in known })
        }
        override suspend fun went(friend: Friend, events: List<YoEvent>, began: Session<Core>, client: Core, said: (String) -> Unit) {
            said("sent"); bar += "sent"; yield()
            known += friend.name.removePrefix("name:")
            if (world.random.nextInt(8) == 0) throw YoException.Save("the list")
        }
        override suspend fun after(error: Exception, began: Session<Core>) {}
        override fun says(friend: Friend, text: ProductText): String {
            val kept = unsent.numbers()[friend.target].orEmpty() + unsent.numbers()[friend.name].orEmpty()
            // "Waiting to Send" says nothing of those that ask for a tap: of one the core has, or of those kept by the name.
            if (text == ProductText.WAITING_TO_SEND) for (target in setOf(friend.target, friend.name)) {
                if (target in unsent.offline()) promised += unsent.numbers()[target].orEmpty()
            } else promised -= kept.toSet()
            // Not of one whose Yos may move from the name to the user meanwhile.
            if (friend.key != "typed" && text == ProductText.WAITING_TO_SEND && kept.isNotEmpty() && friend.target !in unsent.offline())
                failures += AssertionError("${friend.target} told to wait, and asks for a tap")
            bar += text.name; world.note("${friend.target}: $text"); return text.name
        }
        val bar = ArrayList<String>()
        override fun slow(friend: Friend) { bar += "sending" }
        override fun asks(target: String) {}
        override fun banner(problem: ProductProblem, stays: Boolean) { banner += problem; if (stays) standing = problem }
        override fun bannerOver(problem: ProductProblem) { if (standing == problem) standing = null }
        override fun nobodyIn(group: Friend) {}

        fun tap(target: String, tap: String? = null) = sessions.now?.let { began ->
            scope.launch(world.time) { sends.send(friend(target)!!, began, tap) }
        }
        fun tapBar(target: String) = scope.launch(world.time) { sends.retry(target) }
        fun all() = unsent.targets().sumOf(unsent::count)
        fun asking() = unsent.targets().filter { it !in unsent.offline() }.sumOf(unsent::count)
    }

    private class Run(seed: Int) {
        val random = Random(seed)
        val time = Clockwork(random)
        val world = World(random, time)
        var app = App(world, 1)
        var account: Int? = 1
        /** Taps of the account in now, and those that may be gone: Yo ended right after them, or their "Not Sent" was all. */
        var tapped = 0
        var mayBeGone = 0
        var recent = ArrayList<Long>()
        /** On disk at once: gone only where Yo ended in the very moment of the tap. */
        var firsts = ArrayList<Long>()
        var before = 0

        fun ended() = (world.arrived.filter { it.first == account }.map { it.third } + world.refused.filter { it.first == account }.map { it.second }).toSet().size
        /** Yo ends here: what says that it waits is on disk, but for the last half second. */
        fun end() {
            val young = recent.count { time.now - it <= 600 } + firsts.count { it == time.now }
            val disk = UnsentYos(world, clock = { 0 }) {}.let { kept ->
                val was = world.dead; world.dead = true // reads only
                runCatching { kept.load() }; world.dead = was; kept
            }
            val there = disk.numbers().values.flatten().toSet() + account?.let { world.cores[it]?.numbers?.keys }.orEmpty()
            val gone = app.unsent.numbers().values.flatten() - there
            assertEquals("told to wait, and not on disk", emptyList<String>(), gone.filter { it in app.promised })
            // In the sign-out what is kept goes first: the account may be there still, its Yos not.
            mayBeGone += if (account != null && app.sessions.now == null) tapped else young + gone.size
            world.note("Yo ended")
            app.job.cancel(); world.dead = true; time.forgetAll()
        }
        fun start() {
            world.dead = false; world.endsIn = -1
            app = App(world, account); recent.clear(); firsts.clear()
            world.note("Yo starts")
        }
        fun pass(ms: Long) {
            time.pass(ms) { world.dead }
            app.failures.firstOrNull()?.let { throw it }
            if (world.dead) { end(); time.now += random.nextLong(0, 2 * 3_600_000); start() }
            if (account != null && app.sessions.now == null) { account = null }
            check()
        }
        fun check() {
            val now = account ?: return
            val mine = world.arrived.filter { it.first == now }
            assertEquals("twice", mine.size, mine.map { it.third }.toSet().size)
            assertTrue("$tapped tapped, ${mine.size} arrived", mine.size <= before + tapped)
        }
        fun step() {
            when (random.nextInt(24)) {
                in 0..6 -> if (account != null && app.sessions.now != null) repeat(random.nextInt(1, 4)) {
                    val to = TARGETS.random(random)
                    app.tap(to)?.let { tapped++; (if (to in app.known) recent else firsts) += time.now; world.note("tap $to") }
                }
                7 -> app.unsent.targets().randomOrNull(random)?.let { app.tapBar(it) }
                8, 9 -> { world.network = !world.network; if (world.network) app.sends.repeater.now() }
                10 -> app.sends.repeater.now()
                11 -> world.endsIn = random.nextInt(0, 9)
                12 -> { end(); time.now += listOf(0L, 5_000L, 2 * 3_600_000L).random(random); start() }
                13, 14 -> app.sessions.now?.client?.closed = true
                15 -> world.unreadable = !world.unreadable
                16 -> world.full = !world.full
                17 -> { world.clockWrong = !world.clockWrong; world.off = if (world.clockWrong) random.nextLong(-9, 9) * 86_400_000L else 0 }
                18 -> world.hub = Says.entries.random(random)
                19 -> world.hub = Says.Takes
                20 -> if (random.nextInt(4) == 0) when {
                    account == null -> { account = random.nextInt(1, 3); tapped = 0; mayBeGone = 0; before = ended(); world.cores.remove(account); app.job.cancel(); time.forgetAll(); start() }
                    random.nextBoolean() -> { val a = app; a.scope.launch(time) { a.signOut() }; pass(1) }
                    else -> world.replaced = true
                }
                21 -> pass(random.nextLong(1, 40) * 3_600_000L / 2)
                else -> {}
            }
            if (account == null) world.replaced = false
            pass(listOf(0L, 3L, 100L, 700L, 5_000L, 40_000L).random(random))
        }
        /** One after the other, up to 9 s each at a slow hub, after the try still under way. */
        fun enough() = 150_000L + 10_000 * app.all()
        fun settle() {
            // Offline: tried, but never in a loop.
            world.network = false; world.endsIn = -1; world.replaced = false
            pass(200_000)
            val before = world.asked
            pass(3_600_000)
            val most = 40 * 3600 / 30 * 2
            assertTrue("${world.asked - before} tries in an hour offline", world.asked - before <= most)
            // All is well again.
            world.apply { full = false; clockWrong = false; off = 0; unreadable = false; hub = Says.Takes; network = true }
            app.sends.repeater.now()
            pass(enough())
            val now = account
            if (now == null) { assertEquals("kept after the sign-out", 0, app.all()); assertEquals(null, world.files["unsent-yos"]); return }
            assertEquals("it waits still", 0, app.all() - app.asking())
            assertEquals("the core has it still", 0, world.cores[now]?.outbox.orEmpty().size)
            assertEquals("the banner stays", null, app.standing)
            app.sends.also { app.unsent.targets().forEach(app::tapBar) }
            pass(enough())
            assertEquals("\"Not Sent\" tapped, and it does not go", 0, app.all())
            val ends = ended() - this.before
            assertTrue("$tapped tapped, $ends ended, $mayBeGone may be gone", ends in tapped - mayBeGone..tapped)
        }
    }

    /** The client closed with a Yo in the core's outbox alone: it is opened again and the Yo goes. */
    @Test fun aClosedClientsOutboxGoes() {
        val run = Run(1); val client = run.app.sessions.now!!.client
        client.saved.outbox += "n1" to "anna"
        client.closed = true
        run.app.sends.repeater.now()
        run.time.pass(200_000) { false }
        assertEquals(listOf("n1"), run.world.arrived.map { it.third })
    }

    /** The first to somebody: nothing but Yo has it until the hub said who that is. Yo ended right after the tap, it goes once. */
    @Test fun aFirstYoIsKeptFromTheTapOn() {
        for (seed in 1..60) for (cut in listOf(0L, 1L, 20L, 200L, 499L)) for (network in listOf(true, false)) {
            val run = Run(seed)
            run.world.network = network
            run.app.tap("typed"); run.tapped++
            run.time.pass(cut) { false }
            run.end(); run.start()
            run.world.network = true; run.app.sends.repeater.now()
            run.time.pass(200_000) { false }
            assertEquals("seed $seed, ended after $cut ms, network $network", 1, run.world.arrived.size)
            assertEquals(0, run.app.all())
        }
    }

    /** A friend added, also one removed before (their last Yo is still noted): the Yo is on disk before they are. Yo ended
     *  right then, or at any moment of the send, it goes once. */
    @Test fun aYoHeldForAFriendJustAddedGoesOnce() {
        for (seed in 1..60) for (cut in listOf(null, 0L, 1L, 20L, 200L, 499L, 2_000L, 200_000L)) for (network in listOf(true, false)) {
            val run = Run(seed)
            run.app.known += "anna"
            run.world.network = network
            val app = run.app; val friend = app.friend("anna")!!; val began = app.sessions.now!!
            val number = app.sends.hold(friend, began); run.tapped++
            assertTrue("on disk", UnsentYos(run.world, clock = { 0 }) {}.also { it.load() }.has(friend.target, number))
            if (cut != null) { app.scope.launch(run.time) { app.sends.send(friend, began, number = number) }; run.time.pass(cut) { false } }
            run.end(); run.start()
            run.world.network = true; run.app.sends.repeater.now()
            run.time.pass(200_000) { false }
            assertEquals("seed $seed, ended after $cut ms, network $network", listOf(number), run.world.arrived.map { it.third })
            assertEquals(0, run.app.all())
        }
    }

    /** "Sending" from half a second on, once, and nothing of it after the end; not for a quick one nor a widget's. */
    @Test fun aSlowOneSaysSending() {
        val seen = HashSet<List<String>>()
        for (seed in 1..200) for (to in listOf("anna", "typed")) for (known in listOf(true, false)) for (tap in listOf(null, "t1")) {
            val run = Run(seed)
            if (known) run.app.known += to
            run.app.tap(to, tap)
            run.time.pass(499) { false }
            assertTrue("too soon: ${run.app.bar}", "sending" !in run.app.bar)
            run.time.pass(60_000) { false }
            assertEquals("sent", run.app.bar.last())
            if (tap == null) seen += run.app.bar.toList() else assertEquals(listOf("sent"), run.app.bar)
        }
        assertEquals(setOf(listOf("sent"), listOf("sending", "sent")), seen)
    }

    /** The widget's work stopped while its Yo waited its turn: run anew it finds the Yo kept and sends none; it goes by itself. */
    @Test fun aStoppedWidgetTapGoesByItself() {
        val run = Run(1); val app = run.app
        app.scope.launch(run.time) { app.sends.turn(app.friend("anna")!!).withLock { delay(2_000) } }
        run.time.pass(1) { false }
        val work = app.tap("anna", "t1")!!
        run.time.pass(1_000) { false }
        assertEquals("anna", app.unsent.of("t1"))
        work.cancel()
        run.time.pass(60_000) { false }
        assertEquals(listOf("t1"), run.world.arrived.map { it.third })
        assertEquals(0, app.all())
    }

    /** Kept by the name, of an older install; the user is known by now, and the bar's tap comes with that. */
    @Test fun oneKeptByTheNameGoesForTheBarsTap() {
        val run = Run(1); val app = run.app
        app.unsent.add("name:typed", "n1", null)
        app.known += "typed"
        app.tapBar("typed")
        run.time.pass(60_000) { false }
        assertEquals(listOf("n1"), run.world.arrived.map { it.third })
        assertEquals(0, app.all())
    }

    /** Gone while the storage was full, so the disk has it still: off it before the core forgets its number for a new one. */
    @Test fun oneOverAsTheStorageWasFullGoesNoSecondTime() {
        val run = Run(1); val app = run.app; val world = run.world
        app.unsent.hold("ben", "n1", null)
        world.cores.getOrPut(1) { World.Saved() }.numbers["n1"] = run.time.now
        world.full = true
        app.unsent.done("ben", "n1")
        run.time.now += 2 * 3_600_000
        app.tap("ben", "n2"); run.time.pass(100) { false }
        assertEquals("the core is not asked before", 0, world.asked)
        world.full = false
        app.tap("anna", "n3")
        run.time.pass(60_000) { false }
        run.end(); run.start()
        run.app.tapBar("ben")
        run.time.pass(200_000) { false }
        assertEquals(listOf("n2", "n3"), world.arrived.map { it.third }.sorted())
    }

    /** "Send Again" of what nobody got takes a new number too: what went before is off the disk first, or it does not go. */
    @Test fun sendAgainTakesNoNumberBeforeTheDiskIsMade() {
        val run = Run(1); val app = run.app; val world = run.world
        app.unsent.add("ben", "n1", null)
        // It went as Yo ended, before that was heard.
        world.cores.getOrPut(1) { World.Saved() }.numbers["n1"] = run.time.now
        run.time.now += 2 * 3_600_000
        val core = app.sessions.now!!.client
        world.full = true
        val refused = runCatching { app.sends.ready(core) }.exceptionOrNull()
        assertTrue("$refused", refused is YoException.Save)
        world.full = false
        app.sends.ready(core)
        assertEquals("off the disk", emptyMap<String, List<String>>(), UnsentYos(world, clock = { run.time.now }) {}.also { it.load() }.numbers())
    }

    /** Failed just as the account signs out: it is not kept past the sign-out's clearing, and nothing is told. */
    @Test fun aFailureInTheSignOutKeepsNothing() {
        val run = Run(1); val app = run.app
        run.world.hub = Says.Refuses
        app.tap("anna")
        val sending = kotlin.concurrent.thread(start = false) { run.time.pass(20_000) { false } }
        app.sessions.clearing {
            sending.start(); sending.join(500)
            assertEquals("it waits for the sign-out", 0, app.all())
            app.sessions.end()
        }
        sending.join()
        assertEquals(0, app.all())
        assertEquals(null, run.world.files["unsent-yos"])
        assertEquals(emptyList<ProductProblem>(), app.banner)
    }

    @Test fun whateverHappensEachEndsOnce() {
        val first = System.getProperty("yo.seed")?.toIntOrNull() ?: Random.nextInt(1, 1_000_000_000)
        val runs = System.getProperty("yo.runs")?.toIntOrNull() ?: 3000
        println("YoSendsTest: seeds $first to ${first + runs - 1}")
        val bad = ArrayList<String>()
        for (seed in first until first + runs) {
            val run = Run(seed)
            try { repeat(run.random.nextInt(5, 40)) { run.step() }; run.settle() }
            catch (e: Throwable) { bad += "seed $seed: $e\n   " + run.world.trail.takeLast(12).joinToString("\n   ") }
        }
        assertTrue("${bad.size} of $runs, the first:\n" + bad.take(3).joinToString("\n"), bad.isEmpty())
    }

    /** What passes is waited for, by the core's word; for any other the bar asks. It goes once either way. */
    @Test fun whatPassesWaitsAndTheRestAsks() {
        val waits = listOf(YoException.Network("no way"), YoException.Closed(), YoException.Clock(), YoException.Refused(503u),
            YoException.Save("Busy"), YoException.Save("the turn on the state ended"), YoException.Save("Full"))
        val asks = listOf(YoException.Save("undelivered"), YoException.Save("Io/5386"), YoException.State(), YoException.Refused(400u))
        for (error in waits + asks) {
            val run = Run(1)
            run.world.fails = error
            run.app.tap("anna"); run.tapped++
            run.pass(1_500)
            assertEquals("$error", if (error in waits) 0 else 1, run.app.asking())
            assertEquals("$error", 1, run.app.all())
            run.world.fails = null
            run.settle()
            assertEquals("$error", 1, run.world.arrived.size)
        }
    }

    /** Yo is left: a worker goes for a Yo on its way and for one without a network, not for one that asks for a tap. */
    @Test fun whatGoesByItselfNeedsAWorker() {
        for ((error, more) in listOf(null to false, YoException.Network("no way") to true, YoException.Refused(400u) to false)) {
            val run = Run(1)
            assertEquals("nothing sent", false, run.app.sends.goesOn())
            run.world.fails = error
            run.app.tap("anna"); run.tapped++
            run.pass(1)
            if (error == null) assertEquals("on its way", true, run.app.sends.goesOn())
            run.pass(if (error == null) 20_000 else 1_500)
            assertEquals("$error", more, run.app.sends.goesOn())
            run.world.fails = null
            run.settle()
            assertEquals("$error, all well again", false, run.app.sends.goesOn())
        }
    }

    private companion object {
        val FRIENDS = listOf("anna", "ben", "typed")
        val TARGETS = listOf("anna", "ben", "typed", "group:one")
    }
}
