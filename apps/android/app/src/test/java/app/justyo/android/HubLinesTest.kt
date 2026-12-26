package app.justyo.android

import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

/** "Offline" tapped: new connections, the inbox's look from before ends at once, nothing that sends is cut off. */
class HubLinesTest {
    private val server = ServerSocket(0)
    private val requests = CopyOnWriteArrayList<kotlin.Pair<String, Socket>>()
    private var now = 0L
    private val others = AtomicInteger()
    /** What closes sockets, held back when a test says so. */
    @Volatile private var held: MutableList<() -> Unit>? = null
    private val lines = HubLines({ now }, { others.incrementAndGet() }, { work -> held?.add(work) ?: work() }) { OkHttpClient.Builder().readTimeout(20, TimeUnit.SECONDS).build() }
    init {
        // A hub that takes each request and answers only when told to.
        thread(isDaemon = true) { runCatching { while (true) server.accept().let { socket -> thread(isDaemon = true) { runCatching {
            val input = socket.getInputStream().bufferedReader()
            while (true) {
                val first = input.readLine() ?: break
                while (input.readLine().isNotEmpty()) Unit
                requests += first to socket
            }
        } } } } }
    }
    @After fun end() = server.close()

    private lateinit var asked: Request
    private lateinit var last: okhttp3.Call
    private class Asked { @Volatile var code = 0; lateinit var on: Thread; fun ends(ms: Long): Boolean { on.join(ms); return !on.isAlive } }
    private fun ask(method: String, path: String, line: OkHttpClient = lines.signed, began: Int? = null) = Asked().also { asked ->
        val url = Request.Builder().url("http://127.0.0.1:${server.localPort}$path").method(method, if (method == "GET") null else "".toRequestBody())
        this.asked = HubLines.mark(url, method, path, began).build()
        val call = line.newCall(this.asked)
        last = call
        val before = requests.size
        asked.on = thread { runCatching { call.execute().use { asked.code = it.code } } }
        for (i in 0..200) if (requests.size == before) Thread.sleep(10)
    }
    private fun answer(path: String) = requests.first { path in it.first }.second.getOutputStream().run {
        write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".toByteArray()); flush()
    }

    private fun reply(to: Socket) = to.getOutputStream().run { write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".toByteArray()); flush() }
    private fun answerLast() = reply(requests.last().second)
    private fun answerAll() = requests.forEach { runCatching { reply(it.second) } }

    @Test fun theInboxLookEndsAtOnceAndASendGoesOn() {
        val look = ask("GET", "/v1/inbox?wait=25")
        val send = ask("POST", "/v1/messages")
        val told = AtomicInteger()
        assertTrue(lines.renew { assertTrue("told before the look ends", look.on.isAlive); told.incrementAndGet() })
        assertEquals(1, told.get())
        assertTrue("the look from before ends", look.ends(2_000))
        assertFalse("a send is not cut off", send.ends(300))
        answer("/v1/messages")
        assertTrue(send.ends(2_000))
        assertEquals(200, send.code)
        assertEquals("sent once", 1, requests.count { "/v1/messages" in it.first })
    }

    @Test fun whatStartsAfterItGoesOnANewConnection() {
        ask("GET", "/v1/devices").let { answer("/v1/devices"); it.ends(2_000) }
        ask("GET", "/v1/again").let { answer("/v1/again"); it.ends(2_000) }
        assertSame("kept between requests", requests[0].second, requests[1].second)
        lines.renew()
        ask("GET", "/v1/new").let { answer("/v1/new"); it.ends(2_000) }
        assertNotSame(requests[0].second, requests[2].second)
    }

    @Test fun aLostNetworkEndsWhatIsUnderWayAndItsConnections() {
        ask("GET", "/v1/devices").let { answer("/v1/devices"); it.ends(2_000) }
        val send = ask("POST", "/v1/messages")
        lines.lost()
        assertTrue("nothing waits for an answer that cannot come", send.ends(2_000))
        assertEquals(0, send.code)
        ask("GET", "/v1/new").let { answer("/v1/new"); it.ends(2_000) }
        assertNotSame("never on a connection of the lost network", requests[0].second, requests.last().second)
        assertFalse("no tap", lines.renewedWithin(60_000))
    }

    @Test fun aLostNetworkEndsAlsoWhatWentOnFromBefore() {
        val send = ask("POST", "/v1/messages")
        lines.changed { }; lines.changed { }
        assertFalse(send.ends(300))
        lines.lost()
        assertTrue(send.ends(2_000))
    }

    @Test fun anotherNetworkEndsTheLookAndLeavesASend() {
        ask("GET", "/v1/devices").let { answer("/v1/devices"); it.ends(2_000) }
        val look = ask("GET", "/v1/inbox?wait=25")
        val send = ask("POST", "/v1/messages")
        repeat(2) { lines.changed { } }
        assertEquals("Cronet's too, each time", 2, others.get())
        assertTrue(look.ends(2_000))
        assertFalse("a send is not cut off", send.ends(300))
        answer("/v1/messages"); assertTrue(send.ends(2_000)); assertEquals(200, send.code)
        ask("GET", "/v1/new").let { answer("/v1/new"); it.ends(2_000) }
        assertTrue("a new connection", requests.dropLast(1).none { it.second === requests.last().second })
        assertFalse("no tap", lines.renewedWithin(60_000))
    }

    @Test fun aLookEndedHereIsNotTheNetworksFault() {
        val cut = ask("GET", "/v1/inbox?wait=25"); val first = asked.tag(HubLines.Look::class.java)!!
        lines.changed { }; assertTrue(cut.ends(2_000)); assertTrue(first.cut)
        val lost = ask("GET", "/v1/inbox?wait=0"); val second = asked.tag(HubLines.Look::class.java)!!
        lines.lost(); assertTrue(lost.ends(2_000)); assertFalse("no network is", second.cut)
    }

    /** Android closes the app's connections soon after it left the front. */
    @Test fun aLookLostAsYoLeftTheFrontIsNotItsNodesFault() {
        fun lost(kept: Boolean = false, before: () -> Unit = {}, after: () -> Unit = {}): Boolean {
            before(); val began = lines.began()
            val look = ask("GET", "/v1/inbox?wait=25", began = began); val tag = asked(last)
            after(); requests.last().second.close(); assertTrue(look.ends(2_000)); assertEquals(0, look.code)
            return lines.excused(tag, kept)
        }
        val front = { lines.inFront(true) }; val away = { lines.inFront(false) }
        assertTrue("begun in front, lost behind", lost(before = front, after = away))
        assertTrue("told only once in front again", lost(before = front, after = { away(); front() }))
        assertFalse("lost in front: the node may be dead", lost(before = front))
        assertFalse("begun behind, after a push", lost(before = away))
        assertFalse("begun behind, lost in front", lost(before = away, after = front))
        assertFalse("a kept connection is lost for real", lost(kept = true, before = front, after = away))
    }

    private fun asked(call: okhttp3.Call) = call.request().tag(HubLines.Look::class.java)!!
    private val questions = AtomicInteger()
    private fun unanswered(there: Boolean, front: Boolean = true) =
        Unanswered(lines, 300, front = { front }, there = { questions.incrementAndGet(); there }, ready = {})
    /** As `HubTransport.request`: asked, and watched. */
    private fun watched(by: Unanswered, method: String, path: String, node: Boolean = false, line: OkHttpClient = lines.signed) =
        ask(method, path, line).also { by.Watch(last, line, node) }

    @Test fun aSendWithoutAnAnswerIsAskedAgainOnANewConnection() {
        val by = unanswered(true)
        val look = ask("GET", "/v1/inbox?wait=25"); val tag = asked(last)
        val first = watched(by, "POST", "/v1/inbox/a"); val second = watched(by, "POST", "/v1/inbox/b")
        assertTrue(first.ends(2_000)); assertTrue(second.ends(2_000)); assertTrue(look.ends(2_000))
        assertFalse("lost, so the silent node rests", tag.cut)
        ask("POST", "/v1/inbox/a").let { answerLast(); assertTrue(it.ends(2_000)); assertEquals(200, it.code) }
        assertTrue("a new connection", requests.dropLast(1).none { it.second === requests.last().second })
        assertEquals("one question for both", 1, questions.get())
        // On the new ones the hub may only be slow: not again so soon, but in the end.
        val slow = watched(by, "POST", "/v1/inbox/c")
        assertFalse(slow.ends(800))
        assertTrue(lines.rest() > 0)
    }

    /** Begun just before the others were found dead: it hung there for its whole time (73 s). */
    @Test fun oneBegunJustBeforeIsFoundByItself() {
        val by = unanswered(true)
        val first = watched(by, "POST", "/v1/inbox/a"); Thread.sleep(250)
        val late = watched(by, "POST", "/v1/inbox/b")
        assertTrue(first.ends(1_000)); assertFalse("not with the first: it has its own time", late.ends(50))
        assertTrue(late.ends(1_000))
    }

    @Test fun aSilentNodeIsLeftEachTime() {
        val by = unanswered(true)
        repeat(3) { assertTrue(watched(by, "POST", "/v1/inbox/a", node = true).ends(1_500)) }
    }

    /** The inbox waits on the signed line, a Yo goes on the anonymous one: at the same silent node. */
    @Test fun aSilentNodeEndsTheLookOnTheOtherLineToo() {
        val by = unanswered(true)
        assertTrue(watched(by, "POST", "/v1/inbox/a", node = true, line = lines.anonymous).ends(1_500))
        val look = ask("GET", "/v1/inbox?wait=25"); val tag = asked(last)
        assertTrue("no new connections so soon", lines.rest() > 0)
        assertTrue(watched(by, "POST", "/v1/inbox/b", node = true, line = lines.anonymous).ends(1_500))
        assertTrue("incoming waited its 70 s there", look.ends(1_000)); assertFalse(tag.cut)
    }

    @Test fun anOldConnectionFoundDeadLeavesTheLookOnTheNewOne() {
        val by = unanswered(true); val old = lines.anonymous
        val first = watched(by, "POST", "/v1/inbox/a"); Thread.sleep(200)
        val late = watched(by, "POST", "/v1/inbox/b", line = old)
        assertTrue(first.ends(1_000))
        val look = ask("GET", "/v1/inbox?wait=25")
        assertTrue(late.ends(1_000)); assertFalse(look.ends(300))
    }

    @Test fun comingToTheFrontEndsOnlyTheLookFromBefore() {
        val before = ask("GET", "/v1/inbox?wait=25"); val told = AtomicInteger()
        held = mutableListOf()
        lines.opened { told.incrementAndGet() }
        val asked = ask("GET", "/v1/inbox?wait=0")
        held!!.forEach { it() }
        assertTrue(before.ends(1_000)); assertFalse("asked by the return itself", asked.ends(300)); assertEquals(1, told.get())
    }

    @Test fun withoutTheHubOrInTheBackgroundNothingEnds() {
        val behind = watched(unanswered(true, front = false), "POST", "/v1/inbox/b")
        assertFalse(behind.ends(800)); assertEquals(0, questions.get())
        val send = watched(unanswered(false), "POST", "/v1/inbox/a")
        assertFalse(send.ends(800)); assertEquals(1, questions.get())
        answerAll(); assertTrue(send.ends(2_000)); assertEquals(200, send.code)
    }

    /** No network at the first look, and it comes back without a word: found at a later one. */
    @Test fun aNetworkBackLaterIsFoundToo() {
        val up = java.util.concurrent.atomic.AtomicBoolean()
        val by = Unanswered(lines, 200, System::nanoTime, { true }, { up.get() }, {})
        val yo = watched(by, "POST", "/v1/inbox/a")
        assertFalse(yo.ends(500)); up.set(true)
        assertTrue("asked once only", yo.ends(4_000))
    }

    /** On one connection, a slow line that is alive: the Yo waits behind a photo whose bytes still leave. */
    @Test fun aYoBehindASlowPhotoWaitsItsTurn() {
        val left = java.util.concurrent.atomic.AtomicLong(); val leaves = java.util.concurrent.atomic.AtomicBoolean(true)
        val by = Unanswered(lines, 200, System::nanoTime, { true }, { true }, {}, sent = { if (leaves.get()) left.addAndGet(QUIET) else left.get() })
        ask("PUT", "/v1/blobs/t/x"); by.Upload(last, lines.signed, true, 60_000, 60, shares = lines.signed) { left.get() }
        val yo = watched(by, "POST", "/v1/inbox/a", node = true)
        assertFalse(yo.ends(1_000)); leaves.set(false)
        assertTrue("nothing leaves any more: dead", yo.ends(2_000))
    }

    /** Two uploads, one on the Yo's dead connection and one on another that lives: the bytes are the other's. */
    @Test fun aYoOnADeadConnectionIsFoundBesideTwoPhotos() {
        val left = java.util.concurrent.atomic.AtomicLong()
        val by = Unanswered(lines, 200, System::nanoTime, { true }, { true }, {}, sent = { left.addAndGet(QUIET) })
        val there = ask("PUT", "/v1/blobs/t/x"); by.Upload(last, lines.signed, true, 60_000, 60, shares = lines.signed) { left.get() }
        val other = ask("PUT", "/v1/blobs/t/y"); by.Upload(last, lines.up, false, 60_000, 60) { left.get() }
        assertTrue("it waited for the other photo", watched(by, "POST", "/v1/inbox/a", node = true).ends(1_500))
        // Only the Yo goes again: both photos go on where they are, the one there may live after all.
        assertFalse(there.ends(300)); assertFalse(other.ends(300))
        answerAll()
        for (photo in listOf(there, other)) { assertTrue(photo.ends(2_000)); assertEquals(200, photo.code) }
    }

    /** Two slow photos, both on the Yo's connection: what leaves is on it, so the Yo waits, and nothing there ends. */
    @Test fun aYoBehindTwoSlowPhotosWaitsItsTurn() {
        val left = java.util.concurrent.atomic.AtomicLong()
        val by = Unanswered(lines, 200, System::nanoTime, { true }, { questions.incrementAndGet(); true }, {}, sent = { left.addAndGet(QUIET) })
        val photos = listOf("x", "y").map { name ->
            ask("PUT", "/v1/blobs/t/$name").also { by.Upload(last, lines.signed, true, 200, 60, shares = lines.signed) { left.get() } }
        }
        val yo = watched(by, "POST", "/v1/inbox/a", node = true)
        assertFalse(yo.ends(1_500)); assertEquals("nobody asked", 0, questions.get())
        answerAll()
        for (one in photos + yo) { assertTrue(one.ends(2_000)); assertEquals(200, one.code) }
    }

    /** The photo has a connection of its own: what leaves there says nothing about the Yo's. */
    @Test fun aYoOnADeadConnectionIsFoundBesideAPhoto() {
        val left = java.util.concurrent.atomic.AtomicLong()
        val by = Unanswered(lines, 200, System::nanoTime, { true }, { true }, {}, sent = { left.addAndGet(QUIET) })
        ask("PUT", "/v1/blobs/t/x"); by.Upload(last, lines.up, true, 60_000, 60) { left.get() }
        assertTrue("it waited for the photo", watched(by, "POST", "/v1/inbox/a", node = true).ends(1_500))
    }

    @Test fun whatMayOnlyBeSlowGoesOn() {
        val upload = ask("PUT", "/v1/blobs/x"); val signUp = ask("POST", "/v1/register"); val write = ask("PUT", "/v1/storage")
        assertTrue(watched(unanswered(true), "POST", "/v1/inbox/a").ends(2_000))
        for (it in listOf(upload, signUp, write)) assertFalse(it.ends(200))
    }

    /** An upload whose bytes leave as [sent] says; its times a fiftieth of the phone's (200 ms, then 60). */
    private fun rising(by: Unanswered, node: Boolean = true, sent: () -> Long) =
        ask("PUT", "/v1/blobs/t/x").also { by.Upload(last, lines.signed, node, 200, 60, sent = sent) }
    /** As [unanswered], the time that passes its own (the test's `now` stands). */
    private fun running(there: Boolean = true, front: Boolean = true) =
        Unanswered(lines, 300, System::nanoTime, { front }, { questions.incrementAndGet(); there }, {})

    @Test fun anUploadAtASilentNodeIsLostSoonAndGoesAgain() {
        val by = running(); val began = System.nanoTime(); val look = ask("GET", "/v1/inbox?wait=25"); val tag = asked(last)
        // All of it left at once, a ping now and then: nothing comes back.
        val upload = rising(by) { 200_000 + (System.nanoTime() - began) / 1_000_000 }
        assertTrue("it hung for 70 s", upload.ends(2_000)); assertEquals(0, upload.code)
        assertTrue("the inbox waits there no more either", look.ends(1_000)); assertFalse("lost, so the node rests", tag.cut)
        ask("PUT", "/v1/blobs/t/y").let { answerLast(); assertTrue(it.ends(2_000)); assertEquals(200, it.code) }
    }

    @Test fun aSlowUploadGoesOnHoweverLongItTakes() {
        val began = System.nanoTime()
        // The app handed all over long ago; it leaves at twice QUIET in each window.
        val upload = rising(running()) { (System.nanoTime() - began) / 1_000_000 * (2 * QUIET / 200) }
        assertFalse(upload.ends(2_000)); assertEquals("nobody asked", 0, questions.get())
        answerAll(); assertTrue(upload.ends(2_000)); assertEquals(200, upload.code)
    }

    /** A tunnel: nothing leaves, then the network is back and the upload sends on just as the hub was asked. */
    @Test fun anUploadThatGoesOnAfterAPauseIsLeft() {
        val left = java.util.concurrent.atomic.AtomicLong()
        val by = Unanswered(lines, 300, System::nanoTime, { true }, { questions.incrementAndGet(); left.addAndGet(QUIET); true }, {})
        val going = thread { while (questions.get() == 0) Thread.sleep(1); repeat(150) { left.addAndGet(QUIET); Thread.sleep(10) } }
        val upload = rising(by) { left.get() }
        going.join(); assertFalse(upload.ends(50)); assertTrue(questions.get() > 0)
        answerAll(); assertTrue(upload.ends(2_000)); assertEquals(200, upload.code)
    }

    @Test fun anUploadIsLeftWithoutTheHubInTheBackgroundOrUncounted() {
        for ((by, sent) in listOf(running(there = false) to 0L, running(front = false) to 0L, running() to -1L)) {
            val upload = rising(by) { sent }
            assertFalse(upload.ends(900)); answerLast(); assertTrue(upload.ends(2_000)); assertEquals(200, upload.code)
        }
    }

    @Test fun theSharedNameHasTwiceTheTime() {
        val upload = rising(running(), node = false) { 0 }
        assertFalse(upload.ends(350)); assertTrue(upload.ends(2_000))
    }

    /** The phone's times by 25. [sent]: what left it, the second's own not in it. */
    private class Raced(val race: UploadRace, val upload: Thread, val ends: java.util.concurrent.CompletableFuture<Result<Unit>>)
    private fun raced(quick: Boolean = true, sent: () -> Long, front: () -> Boolean = { true }, second: (UploadRace.Way) -> Unit): Raced {
        val by = Unanswered(lines, 300, System::nanoTime, front, { true }, {},
            beside = { questions.incrementAndGet(); if (quick) lines.beside() else null })
        val race = UploadRace { second(UploadRace.current.get()!!) }
        val ends = java.util.concurrent.CompletableFuture<Result<Unit>>()
        val upload = thread(isDaemon = true) {
            ends.complete(runCatching { race.run {
                val call = lines.signed.newCall(Request.Builder().url(url("/v1/blobs/t/first")).put(ByteArray(9).toRequestBody()).build())
                UploadRace.current.get()!!.call = call
                val watch = by.Upload(call, lines.signed, false, 100_000, 60, race, 200, sent = sent)
                try { call.execute().use { check(it.code == 200) } } finally { watch.end() }
            } })
        }
        return Raced(race, upload, ends)
    }
    private fun url(path: String) = "http://127.0.0.1:${server.localPort}$path"
    private fun beside(way: UploadRace.Way, body: okhttp3.RequestBody = ByteArray(9).toRequestBody()) {
        val call = way.lines!!.signed.newCall(Request.Builder().url(url("/v1/blobs/t/second")).put(body).build())
        way.call = call
        call.execute().use { check(it.code == 200) { "refused" } }
    }
    private fun until(what: String, ms: Long = 2_000, ok: () -> Boolean) {
        val end = System.nanoTime() + ms * 1_000_000
        while (!ok()) { assertTrue(what, System.nanoTime() < end); Thread.sleep(5) }
    }

    @Test fun aSilentUploadGoesAgainBesideItOnceAndTheFirstThereCounts() {
        val r = raced(sent = { 0 }) { beside(it) }
        until("the second") { requests.any { "second" in it.first } }
        assertFalse("the first goes on", r.ends.isDone)
        answerLast()
        assertTrue(r.ends.get(2, TimeUnit.SECONDS).isSuccess)
        assertEquals("one question", 1, questions.get()); assertEquals(1, requests.count { "second" in it.first })
        assertTrue("on a connection of its own", requests.first { "first" in it.first }.second !== requests.first { "second" in it.first }.second)
    }

    @Test fun theFirstStillGetsThereWithTheSecondRefusedOrUnderWay() {
        for (refused in listOf(true, false)) {
            requests.clear()
            var ended: Throwable? = null
            val r = raced(sent = { 0 }) { way -> if (refused) error("503") else runCatching { beside(way) }.onFailure { ended = it }.getOrThrow() }
            until("asked") { r.race.tried }
            if (!refused) until("under way") { requests.any { "second" in it.first } }
            Thread.sleep(400)
            assertFalse(r.ends.isDone); assertTrue("never a third", requests.count { "second" in it.first } <= 1)
            answer("first")
            assertTrue(r.ends.get(2, TimeUnit.SECONDS).isSuccess)
            if (!refused) { until("the second ends") { !r.race.under }; assertNotNull(ended) }
        }
    }

    @Test fun noSecondWithoutSilenceOrAQuickAnswer() {
        val began = System.nanoTime()
        val slow = raced(sent = { (System.nanoTime() - began) / 1_000_000 * (2 * SILENT / 200) }) { fail("a second") }
        Thread.sleep(900); assertEquals(0, questions.get()); answer("first"); assertTrue(slow.ends.get(2, TimeUnit.SECONDS).isSuccess)
        requests.clear()
        val far = raced(quick = false, sent = { 0 }) { fail("a second") }
        Thread.sleep(900); assertTrue("asked now and then: ${questions.get()}", questions.get() in 2..5)
        answer("first"); assertTrue(far.ends.get(2, TimeUnit.SECONDS).isSuccess)
    }

    /** All of it left at once: up to 16 s (here 640 ms) on the slowest line. Dead is only what is silent beyond that. */
    @Test fun whatLeftMayStillBeOnItsWay() {
        val asks = AtomicInteger()
        val r = raced(sent = { if (asks.getAndIncrement() == 0) 0 else 500_000 }) { error("refused") }
        Thread.sleep(900); assertEquals("asked too soon", 0, questions.get())
        until("asked") { r.race.tried }
        answer("first"); assertTrue(r.ends.get(2, TimeUnit.SECONDS).isSuccess)
    }

    /** Back in front the connection is most likely dead: half the time, whatever left before. Not once it sends again. */
    @Test fun backInFrontTheSecondGoesSooner() {
        for (goesOn in listOf(false, true)) {
            requests.clear(); questions.set(0)
            val began = System.nanoTime(); fun ms() = (System.nanoTime() - began) / 1_000_000
            val asks = AtomicInteger()
            val r = raced(sent = { if (asks.getAndIncrement() == 0) 0 else 500_000 + if (goesOn) (ms() - 400).coerceAtLeast(0) * 1_000 else 0 },
                front = { ms() > 420 }) { error("refused") }
            Thread.sleep(620)
            assertEquals(!goesOn, r.race.tried)
            answer("first"); assertTrue(r.ends.get(2, TimeUnit.SECONDS).isSuccess)
        }
    }

    /** Only paused: it sends on within the second's trial. */
    @Test fun theSecondEndsWhenTheFirstSendsAgain() {
        val sent = java.util.concurrent.atomic.AtomicLong()
        var race: UploadRace? = null
        var given = 0L
        val r = raced(sent = { sent.get() + (race?.handed?.get() ?: 0) }) { way ->
            race = way.race
            beside(way, way.race.Trial(ByteArray(900_000), null, 3_000))
        }
        until("its first piece", 6_000) { r.race.handed.get() == UploadRace.TRIAL.toLong() }
        sent.addAndGet(2 * UploadRace.AGAIN)
        until("left alone", 6_000) { !r.race.under }
        given = r.race.handed.get()
        assertEquals("its first piece only", UploadRace.TRIAL.toLong(), given)
        assertFalse(r.ends.isDone)
        answer("first"); assertTrue(r.ends.get(2, TimeUnit.SECONDS).isSuccess)
    }

    @Test fun bothFailedIsTheFirstsFailure() {
        val r = raced(sent = { 0 }) { error("second") }
        until("asked") { r.race.tried && !r.race.under }
        requests.first { "first" in it.first }.second.close()
        assertTrue(r.ends.get(2, TimeUnit.SECONDS).exceptionOrNull() is java.io.IOException)
    }

    /** A Yo beside a video's way up shares no connection with it; found dead, that one is made anew like the others. */
    @Test fun anUploadHasAConnectionOfItsOwn() {
        val upload = ask("PUT", "/v1/blobs/t/x", lines.up); val yo = ask("POST", "/v1/inbox/a", lines.anonymous)
        val (one, other) = requests.takeLast(2).map { it.second }
        assertTrue(one !== other); assertTrue(lines.current(lines.up))
        val before = lines.up
        lines.lost()
        assertTrue(upload.ends(2_000)); assertTrue(yo.ends(2_000)); assertFalse(lines.current(before))
    }

    /** It lasts as long as it needs at 0.5 Mbit/s and as much again; no longer than the hub takes one. */
    @Test fun howLongAnUploadMayTake() {
        assertEquals(listOf(70_000L, 165_600L, 300_000L), listOf(75_000, 3_300_000, 9_000_000).map(HubLines::uploadMs))
    }

    @Test fun onlyATicketsBlobIsAnUpload() {
        assertTrue(HubLines.upload("PUT", "/v1/blobs/t/x"))
        assertFalse(HubLines.upload("GET", "/v1/blobs/t/x")); assertFalse(HubLines.upload("PUT", "/v1/storage")); assertFalse(HubLines.upload("POST", "/v1/ohttp"))
    }

    @Test fun whatHasAnAnswerIsLeftAlone() {
        val by = unanswered(true); val line = lines.signed
        val send = ask("GET", "/v1/storage"); by.Watch(last, line, false).end()
        assertFalse(send.ends(800)); assertEquals(0, questions.get())
    }

    @Test fun whatIsDueAtOnce() {
        fun due(method: String, path: String, size: Int = 100) = HubLines.due(method, path, size)
        assertFalse(due("GET", "/v1/inbox?wait=25&split=1")); assertTrue(due("GET", "/v1/inbox?wait=0&split=1"))
        assertTrue(due("POST", "/v1/inbox/a")); assertTrue(due("POST", "/v1/group-send")); assertTrue(due("POST", "/v1/lookup")); assertTrue(due("GET", "/v1/storage/pages/3"))
        assertFalse("large", due("POST", "/v1/inbox/a", 65_537))
        assertFalse(due("PUT", "/v1/blobs/x")); assertFalse(due("PUT", "/v1/blobs/t/x")); assertFalse(due("GET", "/v1/blobs/x"))
        assertFalse("handed out once", due("GET", "/v1/link/x"))
        assertFalse(due("POST", "/v1/register")); assertFalse(due("PUT", "/v1/storage"))
    }

    @Test fun manyTapsAreOne() {
        val told = AtomicInteger()
        val taps = (1..20).count { lines.renew { told.incrementAndGet() } }
        assertEquals(1, taps); assertEquals(1, told.get())
        val look = ask("GET", "/v1/inbox?wait=0")
        now += TimeUnit.MILLISECONDS.toNanos(HubLines.AGAIN_MS - 1)
        assertFalse(lines.renew()); assertFalse("the look it began goes on", look.ends(300))
        now += TimeUnit.MILLISECONDS.toNanos(1)
        assertTrue(lines.renew()); assertTrue(look.ends(2_000))
    }

    @Test fun onlyTheInboxLooks() {
        assertTrue(HubLines.looks("GET", "/v1/inbox?wait=25&split=1"))
        assertFalse(HubLines.looks("POST", "/v1/inbox"))
        assertFalse(HubLines.looks("GET", "/v1/inboxes"))
        assertFalse(HubLines.looks("GET", "/v1/blobs/a"))
    }
}
