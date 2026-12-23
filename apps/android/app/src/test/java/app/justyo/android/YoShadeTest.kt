package app.justyo.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.ListKind
import kotlin.random.Random

/** Many Yos at once (#54): what is notified, how often it sounds, and what stays away. */
class YoShadeTest {
    /** Android: has what it was given a moment later, never more than 50, no update past five a second. */
    private class Android(private val lag: () -> Long = { LAG }) : Shade {
        class Shown(val ids: List<String>, val kinds: IntArray, val request: Boolean, val first: String, val line: String, val since: Long)
        var time = 100_000L
        val shown = LinkedHashMap<String, Shown>()
        var summary: List<String>? = null
        var names = emptySet<String>()
        var named = 0L
        /** When it was last given a summary. */
        var given = 0L
        var sounds = 0
        val posts = ArrayList<String>()
        var dropped = 0
        var rang: (String) -> Unit = {}
        var cancelled: (String) -> Unit = {}
        private val later = ArrayList<Pair<Long, () -> Unit>>()
        private var between = 0.0
        private var last = 0L
        /** On their way: they count at once, one taken away still does. */
        private val coming = HashSet<String>()

        val idle get() = later.isEmpty()
        fun run(until: Long) {
            time = until
            val due = later.filter { it.first <= time }; later.removeAll(due.toSet()); due.forEach { it.second() }
        }
        /** In the order given. */
        private fun soon(what: (Long) -> Unit) { val at = maxOf(time + lag(), later.lastOrNull()?.first ?: 0); later += at to { what(at) } }
        override fun standing() = Standing(shown.map { (thread, s) -> YoTalk(thread, s.request).apply {
            ids += s.ids; s.kinds.copyInto(kinds); first = s.first; line = s.line; last = ids.maxOf(YoShade::sentAt)
        } }, names.takeIf { summary != null }, 0)
        override fun line(talk: YoTalk) = "${talk.count}× ${talk.thread}"
        override fun post(talk: YoTalk, rings: Boolean) {
            posts += talk.thread
            if (rings) { sounds++; rang(talk.thread) }
            val (ids, kinds) = talk.ids.toList() to talk.kinds.copyOf()
            if (talk.thread in shown) {
                if (!mayUpdate()) return
            } else if ((shown.keys + coming).size + (if (summary != null) 1 else 0) >= YoShade.ANDROID) { dropped++; return }
            if (talk.thread !in shown) mayUpdate(update = false)
            coming += talk.thread
            val (request, first, line) = Triple(talk.request, talk.first, talk.line)
            soon { at -> shown[talk.thread] = Shown(ids, kinds, request, first, line, shown[talk.thread]?.since ?: at); coming -= talk.thread }
        }
        override fun cancel(thread: String) { cancelled(thread); soon { shown -= thread } }
        override fun summary(talks: List<YoTalk>) {
            given = time
            val lines = talks.map { it.line }.ifEmpty { null }; val firsts = talks.mapTo(HashSet()) { it.first }
            if (summary != null && lines != null && !mayUpdate()) return
            soon { at -> named = at; summary = lines; names = firsts }
        }
        /** Android's mean time between an app's posts. */
        private fun mayUpdate(update: Boolean = true): Boolean {
            val mean = 0.7 * between + 0.3 * (time - last) / 1000.0
            if (update && mean < 0.2) { dropped++; return false }
            between = mean; last = time
            return true
        }
    }

    /** Taken in for an account that signs out meanwhile: not notified after its notifications were cleared. */
    @Test fun nothingIsNotifiedAfterTheSignOut() {
        val sessions = Sessions<String>()
        val shade = YoShade(android, sessions::isOver) { android.time }
        fun yo(from: String) = listOf(YoNews(from, "$from/$from/${android.time}", ListKind.YO))
        sessions.begin("A")
        shade.came(yo("anna"), 1); shade.step()
        assertEquals(listOf("anna"), android.posts)
        sessions.end(); shade.clear()
        shade.came(yo("ben"), 1); shade.step()
        sessions.begin("B")
        shade.came(yo("ben"), 1); shade.step()
        assertEquals(listOf("anna"), android.posts)
        shade.came(yo("carl"), 2); shade.step()
        assertEquals(listOf("anna", "carl"), android.posts)
    }

    private val android = Android()
    private var shade = YoShade(android) { android.time }
    private var sent = 0L

    private fun yos(thread: String, n: Int = 1, request: Boolean = false) = List(n) {
        YoNews(thread, "$thread/$thread/${++sent}", ListKind.YO, Friend(name = thread, color = 0, user = thread, request = request))
    }
    private fun came(vararg yos: List<YoNews>) { shade.came(yos.toList().flatten()); pass(0) }
    /** As `YoNotifications` does: `step` whenever it asks for it, for `ms`. */
    private fun pass(ms: Long) {
        val end = android.time + ms
        while (true) {
            val next = shade.step()?.let { android.time + it }
            if (next == null || next > end) break
            android.run(next)
        }
        android.run(end)
    }
    private fun count(thread: String) = android.shown[thread]?.kinds?.sum()
    private fun restart() { val saved = JSONObject(shade.save().toString()); shade = YoShade(android) { android.time }; shade.restore(saved) }

    @Test fun oneYoSoundsAtOnceAndNothingFollows() {
        came(yos("mia"))
        assertTrue(shade.settled)
        pass(LAG)
        assertEquals(1, count("mia")); assertEquals(1, android.sounds); assertNull(android.summary)
        pass(60_000)
        assertEquals(listOf("mia"), android.posts)
    }

    @Test fun aLaterYoSoundsAgain() {
        came(yos("mia")); pass(5_000)
        came(yos("mia")); pass(LAG)
        assertEquals(2, count("mia")); assertEquals(2, android.sounds)
        pass(60_000); assertEquals(2, android.posts.size)
    }

    @Test fun aBurstSoundsOnceAndIsCountedOnce() {
        came(yos("mia")); repeat(19) { pass(50); came(yos("mia")) }
        assertEquals(1, android.sounds)
        pass(10_000)
        assertEquals(20, count("mia")); assertEquals(1, android.sounds); assertEquals(2, android.posts.size)
    }

    @Test fun manyFriendsAtOnceSoundWithTheirFirstAlone() {
        val friends = List(30) { "f$it" }
        came(*friends.map { yos(it) }.toTypedArray())
        assertEquals(30, android.sounds)
        repeat(19) { pass(20); came(*friends.map { yos(it) }.toTypedArray()) }
        pass(30_000)
        assertEquals(List(30) { 20 }, friends.map(::count))
        assertEquals(30, android.sounds); assertEquals(60, android.posts.size); assertEquals(0, android.dropped)
        assertEquals(friends.map { "20× $it" }, android.summary)
    }

    @Test fun manyFriendsOneAfterTheOtherAreAllInTheSummary() {
        repeat(30) { came(yos("f$it")); pass(60) }
        pass(10_000)
        assertEquals(30, android.sounds); assertEquals(30, android.shown.size)
        assertEquals(30, android.summary!!.size); assertEquals(0, android.dropped)
    }

    @Test fun manyFriendsWithoutAPauseAreAllCountedInTheEnd() {
        repeat(20) { repeat(30) { came(yos("f$it")); pass(40) } }
        pass(40_000)
        assertEquals(List(30) { 20 }, List(30) { count("f$it") })
        assertEquals(List(30) { "20× f$it" }, android.summary); assertEquals(0, android.dropped); assertEquals(30, android.sounds)
    }

    @Test fun yosWithoutAPauseAreStillCounted() {
        came(yos("mia")); repeat(15) { pass(1_000); came(yos("mia")) }
        assertTrue(count("mia")!! > 8); assertEquals(1, android.sounds)
    }

    /** Tapped (Android says nothing) or swiped away while more is gathered: it stays away. */
    @Test fun takenAwayAmidABurstItStaysAway() {
        for (after in listOf(LAG, 500L, 1_500L)) {
            came(yos("mia")); pass(LAG); came(yos("mia", 4)); pass(after)
            val sounds = android.sounds
            android.shown -= "mia"
            pass(30_000)
            assertNull(count("mia")); assertEquals(sounds, android.sounds)
            came(yos("mia")); pass(5_000)
            assertEquals(1, count("mia")); assertEquals(sounds + 1, android.sounds)
            android.shown -= "mia"; pass(5_000)
        }
    }

    @Test fun goneRightAfterItWasSeenANewYoBringsItBack() {
        came(yos("mia")); pass(100); shade.threads()
        android.shown -= "mia"
        came(yos("mia")); pass(LAG)
        assertEquals(1, count("mia")); assertEquals(2, android.sounds)
    }

    @Test fun readItGoesAndCountsFromOne() {
        came(yos("mia", 5), yos("leo")); pass(100)
        shade.seen(listOf("mia"))
        came(yos("mia")); pass(10_000)
        assertEquals(1, count("mia")); assertEquals(1, count("leo"))
        shade.seen(listOf("mia")); pass(10_000)
        assertNull(count("mia")); assertEquals(1, count("leo")); assertEquals(listOf("1× leo"), android.summary)
        shade.seen(listOf("leo")); pass(100)
        assertNull(android.summary)
    }

    @Test fun readOnAnotherDeviceItGoesOnlyWithItsNewest() {
        came(yos("mia", 3)); pass(100)
        shade.seen("mia", sent - 1); pass(100); assertEquals(3, count("mia"))
        shade.seen("mia", sent); pass(100); assertNull(count("mia"))
    }

    @Test fun manyReadOneAfterTheOther() {
        came(*List(20) { yos("f$it") }.toTypedArray()); pass(5_000)
        repeat(18) { shade.seen("f$it", sent); pass(20) }
        pass(5_000)
        assertEquals(listOf("1× f18", "1× f19"), android.summary); assertEquals(0, android.dropped)
    }

    @Test fun fiftyStrangersNeverTakeAFriendsPlace() {
        came(yos("leo")); pass(5_000)
        came(*List(50) { yos("s$it", request = true) }.toTypedArray(), yos("mia"))
        pass(10_000)
        assertEquals(1, count("mia")); assertEquals(1, count("leo")); assertEquals(0, android.dropped)
        // The newest have a notification, the others are in the summary.
        assertNotNull(count("s49")); assertNull(count("s0"))
        assertEquals(YoShade.MOST - 1, android.shown.size)
        assertEquals(52, android.summary!!.size); assertTrue("1× s0" in android.summary!!)
        // Never notified and then taken away again.
        assertEquals(android.shown.size, android.posts.size)
        came(yos("s0", request = true)); pass(10_000)
        assertEquals(2, count("s0")); assertNotNull(count("mia"))
    }

    @Test fun waveAfterWaveOfStrangersAndAFriend() {
        repeat(6) { wave -> came(*List(40) { yos("s$wave.$it", request = true) }.toTypedArray()); pass(300) }
        came(yos("mia")); pass(10_000)
        assertEquals(1, count("mia")); assertEquals(0, android.dropped)
        assertTrue(android.shown.size < YoShade.MOST)
    }

    @Test fun manyFriendsLeaveStrangersAFewPlaces() {
        came(*List(20) { yos("s$it", request = true) }.toTypedArray()); pass(5_000)
        came(*List(60) { yos("f$it") }.toTypedArray()); pass(10_000)
        assertEquals(YoShade.STRANGERS, android.shown.keys.count { it.startsWith("s") })
        assertNotNull(count("f59")); assertEquals(0, android.dropped)
    }

    @Test fun oneThatLeftForOthersStaysAway() {
        came(*List(30) { yos("a$it", 2) }.toTypedArray()); pass(100); came(*List(30) { yos("a$it") }.toTypedArray()); pass(100)
        came(*List(35) { yos("b$it") }.toTypedArray()); pass(100)
        val sounds = android.sounds
        pass(30_000)
        assertEquals(35, android.shown.keys.count { it.startsWith("b") }); assertEquals(sounds, android.sounds)
    }

    @Test fun theProcessEndsAmidABurst() {
        came(yos("mia"), yos("leo")); pass(100)
        val more = yos("mia", 19); came(more, yos("leo", 3))
        restart()
        // Leo was swiped away meanwhile.
        android.shown -= "leo"
        came(more.take(0)); pass(10_000)
        assertEquals(20, count("mia")); assertNull(count("leo")); assertEquals(2, android.sounds)
        came(yos("mia"), yos("leo")); pass(10_000)
        assertEquals(21, count("mia")); assertEquals(1, count("leo"))
    }

    /** Ended before anything was saved: the core hands the same Yos over again. */
    @Test fun handedOverAgainTheyDoNotSoundAgain() {
        val yos = yos("mia") + yos("leo")
        came(yos); pass(100)
        shade = YoShade(android) { android.time }; shade.restore(null)
        came(yos); pass(10_000)
        assertEquals(1, count("mia")); assertEquals(2, android.sounds)
        came(yos("mia")); pass(LAG)
        assertEquals(2, count("mia"))
    }

    @Test fun aSavedNumberIsNotTakenForAnotherNotification() {
        came(yos("mia", 5)); pass(100)
        val old = JSONObject(shade.save().toString())
        android.shown -= "mia"; pass(5_000); came(yos("mia")); pass(100)
        shade = YoShade(android) { android.time }; shade.restore(old); pass(10_000)
        assertEquals(1, count("mia"))
    }

    @Test fun theSummaryKeepsItsNamesInTheNextProcess() {
        came(*List(50) { yos("s$it", request = true) }.toTypedArray()); pass(5_000)
        restart(); came(yos("mia")); pass(10_000)
        assertEquals(51, android.summary!!.size)
        // Cleared by the person: nothing of it comes back.
        android.shown.clear(); android.summary = null
        came(yos("mia")); pass(10_000)
        assertEquals(mapOf("mia" to 1), android.shown.mapValues { it.value.kinds.sum() }); assertNull(android.summary)
    }

    /** Time in which Yo does not run (Android froze it): nobody looks. */
    private fun frozen(ms: Long) = android.run(android.time + ms)

    @Test fun swipedAwayWhileFrozenTheNextYoIsNotified() {
        came(yos("mia")); frozen(500)
        android.shown -= "mia"; frozen(300)
        came(yos("mia", 2)); pass(5_000)
        assertEquals(2, count("mia")); assertEquals(2, android.sounds)
    }

    @Test fun swipedAwayWhileFrozenNoUpdateBringsItBack() {
        came(yos("leo")); repeat(9) { pass(1_000); came(yos("leo")) }
        pass(900); came(yos("mia")); shade.came(yos("mia"))
        frozen(300); android.shown -= "mia"; frozen(1_000)
        shade.step(); frozen(600); shade.step(); frozen(50)
        assertEquals(1, android.posts.count { it == "mia" }); assertNull(count("mia"))
    }

    @Test fun allClearedWhileFrozenTheyCountFromOne() {
        came(*List(50) { yos("s$it", request = true) }.toTypedArray()); pass(5_000)
        came(yos("s49", request = true)); pass(2_000)
        frozen(100); assertTrue("2× s49" in android.summary!!)
        android.shown.clear(); android.summary = null; frozen(300)
        came(yos("s0", request = true)); pass(5_000)
        assertEquals(1, count("s0")); assertNull(android.summary)
    }

    /** Ended while Android made room: the core hands them over again. */
    @Test fun whoWaitedForRoomIsNotifiedByTheNextProcess() {
        came(*List(30) { yos("a$it") }.toTypedArray()); pass(5_000)
        val new = List(30) { yos("b$it") }.toTypedArray()
        shade.came(new.toList().flatten()); shade.step()
        assertTrue(shade.waits); restart(); frozen(1_000)
        came(*new); pass(10_000)
        assertEquals(List(30) { 1 }, List(30) { count("b$it") }); assertEquals(60, android.sounds); assertTrue(!shade.waits)
    }

    /** Room for the last ones only after a while, and Android froze Yo right after. */
    private fun postedLate() {
        came(*List(30) { yos("a$it") }.toTypedArray()); pass(5_000)
        shade.came(List(30) { yos("b$it") }.flatten()); shade.step()
        assertTrue(shade.waits)
        frozen(1_900); shade.step(); frozen(LAG)
        assertEquals(1, count("b29")); assertEquals(60, android.sounds)
    }
    @Test fun postedLateItSoundsOnce() {
        postedLate(); frozen(150); came(yos("b29")); pass(10_000)
        assertEquals(2, count("b29")); assertEquals(60, android.sounds); assertEquals(0, android.dropped)
    }
    @Test fun postedLateAndSwipedAwayWhileFrozenItCountsFromOne() {
        postedLate(); frozen(100); android.shown -= "b29"; frozen(100)
        came(yos("b29")); pass(10_000)
        assertEquals(1, count("b29"))
    }

    /** Notified and saved, swiped away, and the core did not know yet: not notified again. */
    @Test fun handedOverAgainWhatWasSwipedAwayStaysAway() {
        val yos = yos("mia"); came(yos); pass(500)
        restart(); android.shown -= "mia"; pass(1_000)
        came(yos); pass(5_000)
        assertNull(count("mia"))
        came(yos("mia")); pass(5_000); assertEquals(1, count("mia"))
    }

    @Test fun aStrangerWithoutRoomDoesNotTakeAFriendsSound() {
        val old = yos("old", request = true)
        came(*List(31) { yos("f$it") }.toTypedArray(), *List(8) { yos("s$it", request = true) }.toTypedArray()); pass(10_000)
        val sounds = android.sounds
        came(yos("f0"), old); pass(LAG)
        assertEquals(sounds + 1, android.sounds); assertEquals(2, count("f0")); assertNull(count("old"))
    }

    /** Nobody looked while it stood (Yo in the background): the next Yo is notified all the same. */
    @Test fun swipedAwaySoonAfterItCameTheNextYoIsNotified() {
        came(yos("mia")); pass(500)
        android.shown -= "mia"
        pass(300); came(yos("mia")); pass(3_000)
        assertEquals(1, count("mia")); assertEquals(2, android.sounds)
    }

    @Test fun allReadInTheNextProcessTheSummaryGoesToo() {
        came(yos("mia"), yos("leo")); pass(5_000)
        restart(); shade.seen(listOf("mia", "leo")); pass(5_000)
        assertNull(android.summary); assertTrue(android.shown.isEmpty())
    }

    @Test fun readWhoTheSummaryAloneNamesIsNotNamedAgain() {
        came(*List(50) { yos("s$it", request = true) }.toTypedArray()); pass(5_000)
        assertTrue(shade.seen(listOf("s0"))); restart(); pass(10_000)
        assertEquals(49, android.summary!!.size); assertTrue("1× s0" !in android.summary!!)
    }

    /** The process ends before the summary names them. */
    @Test fun whoTheSummaryDidNotNameYetIsNamedInTheNextProcess() {
        came(yos("mia"), yos("leo")); pass(5_000)
        came(*List(45) { yos("s$it", request = true) }.toTypedArray()); pass(100)
        restart(); pass(10_000)
        assertEquals(47, android.summary!!.size)
    }

    @Test fun manyNewOnesRightBeforeAnUpdateDoNotCostIt() {
        came(yos("leo"), yos("mia")); pass(1_000)
        came(yos("leo")); repeat(10) { pass(1_000); if (it < 9) came(yos("mia")) else came(*List(10) { n -> yos("n$n") }.toTypedArray()) }
        pass(20_000)
        assertEquals(2, count("leo")); assertEquals(10, count("mia")); assertEquals(0, android.dropped)
    }

    /** Nothing here grows with what comes. */
    @Test fun thousandsOfStrangersAndYosStaySmall() {
        repeat(20) { wave -> came(*List(100) { yos("s$wave.$it", request = true) }.toTypedArray()); pass(300) }
        came(yos("mia", 100_000)); pass(10_000)
        assertEquals(100_000, count("mia")); assertEquals(0, android.dropped)
        assertTrue(android.summary!!.size <= YoShade.NAMED + YoShade.MOST); assertTrue(shade.save().toString().length < 100_000)
    }

    /**
     * Anything in any order: Yos of one or many, tapped or swiped away, all cleared, read, the process ended at any point.
     * Every Yo is notified or seen, nothing cleared comes back without a new one, the numbers are right once it is quiet,
     * and a burst sounds once in a conversation. A person needs 100 ms to clear what they see. Taking in and starting are
     * `Repository.absorb` and `start`, step by step, with what they save.
     */
    @Test fun anythingInAnyOrder() {
        for (seed in 1..SEEDS) Life(seed).let { life ->
            try { life.run() } catch (e: Throwable) { throw AssertionError("seed $seed: ${e.message}\n${life.log.takeLast(25).joinToString("\n")}", e) }
        }
    }

    private class Life(seed: Int) {
        val log = ArrayList<String>()
        private val random = Random(seed)
        private val android = Android { random.nextLong(5, 80) }
        private var shade = YoShade(android) { android.time }
        private var unseen = UnseenYos()
        private var taken = TakenIn()
        private var saved = JSONObject()
        private var sent = 0L
        /** The Yos of each conversation since it was last cleared or read. */
        private val open = HashMap<String, List<String>>()
        /** What the core still has. */
        private val held = ArrayList<YoNews>()
        private val people = List(random.nextInt(1, 40)) { "f$it" } + List(random.nextInt(0, 60)) { "s$it" }
        /** Sounded, and neither cleared nor taken away since. */
        private val rung = HashSet<String>()
        private var cameLast = 0L
        private var cameBefore = 0L
        private var cameSaved = 0L
        private var again = 0

        init {
            android.cancelled = { rung -= it }
            android.rang = { if (!rung.add(it)) {
                assertTrue("$it sounds again after ${android.time - cameBefore} ms", android.time - cameBefore >= YoShade.QUIET_MS)
                assertEquals("sounds for one burst", 1, ++again)
            } }
        }
        private fun note(what: String) { log += "${android.time}: $what" }

        /** As `YoNotifications`: saved once every number is up to date. */
        private fun pass(ms: Long) {
            val end = android.time + ms
            var next = shade.step()
            while (next != null && android.time + next <= end) {
                android.run(android.time + next); check()
                next = shade.step()
                if (next == null) save()
            }
            android.run(end); check()
        }
        /** As `Repository.persist`. */
        private fun save() {
            saved = JSONObject(JSONObject().put("unseen", JSONArray(unseen.all().map { it.json() })).put("notified", shade.save()).toString())
            cameSaved = cameLast; savedAt = android.time; unsaved = false
        }
        private var savedAt = 0L
        /** All cleared, and not saved yet that the summary had named them: ended just then, it would name them again. */
        private var unsaved = false
        private fun ends(why: String, first: () -> Unit = {}): Boolean = (!once && !unsaved && random.nextInt(16) == 0).also { if (it) { first(); restart(why) } }
        private fun check() {
            for ((thread, shown) in android.shown) if (android.time - (left[thread] ?: 0) > 200)
                assertTrue("$thread stands with ${shown.kinds.sum()} of ${open[thread]?.size}", shown.kinds.sum() <= (open[thread]?.size ?: 0))
            assertEquals("dropped by Android", 0, android.dropped)
        }
        /** Read: Android still has them for a moment. */
        private val left = HashMap<String, Long>()

        /** As `Repository.absorb`. */
        private fun came(yos: List<YoNews>, new: Boolean = true) {
            note("${if (new) "came" else "again"} ${yos.groupingBy { it.thread }.eachCount()}")
            if (new) {
                yos.forEach { open[it.thread] = open[it.thread].orEmpty() + it.id }; held += yos
                cameBefore = cameLast; cameLast = android.time
            }
            if (ends("before anything")) return
            again = 0
            var room = false
            android.cancelled = { rung -= it; room = true }
            val news = yos.filter { yo ->
                val first = taken.first(yo.id)
                if (first) unseen.add(UnseenYo(yo.id, yo.thread, yo.thread, YoShade.sentAt(yo.id), yo.kind, null))
                first || taken.handedAgain(yo.id)
            }
            if (news.isNotEmpty()) shade.came(news)
            pass(0)
            // Ended between making room and the save, the names of who made it are lost.
            if (!room && ends("before the list is saved") { cameLast = cameSaved }) return
            save()
            if (ends("before all are notified")) return
            var waited = 0
            while (shade.waits) {
                pass(10); waited += 10; assertTrue("waits", waited < 5_000)
                if (random.nextInt(4) == 0) save()
                if (ends("while they wait")) return
            }
            if (ends("before the save")) return
            save()
            if (ends("before the core knows")) return
            held.clear(); once = false
        }
        /** Cleared before the core knew they were notified: ended yet again before it does, they sound again. */
        private var once = false
        /** As `Repository.start`. */
        private fun restart(why: String) {
            note("process ends $why")
            val end = android.time + random.nextLong(700, 4_000)
            android.run(android.time + 200)
            // What was notified and not saved as such sounds again.
            val told = HashSet<String>()
            saved.optJSONObject("notified")?.let { all -> for (thread in all.keys()) all.optJSONObject(thread)?.getJSONArray("ids")
                ?.let { ids -> for (i in 0 until ids.length()) told += "$thread/${ids.getString(i)}" } }
            if (!once && held.all { it.id in told } && random.nextBoolean()) { clear(ended = true); once = held.isNotEmpty() }
            android.run(end)
            shade = YoShade(android) { android.time }; unseen = UnseenYos(); taken = TakenIn()
            unseen.restore(saved.optJSONArray("unseen")?.let { all -> List(all.length()) { UnseenYo.from(all.getJSONObject(it)) } }.orEmpty())
            shade.restore(saved.optJSONObject("notified")); shade.step(); note("restored")
            if (ends("before the bars")) return
            unseen.all().forEach { taken.kept(it.id) }
            if (ends("before the core is asked")) return
            pass(random.nextLong(0, 500))
            if (held.isNotEmpty()) came(held.toList(), new = false)
        }
        private fun gone(threads: Collection<String>) { open -= threads.toSet(); rung -= threads.toSet() }
        /** Tapped, swiped away, or all of them at once. */
        private fun clear(ended: Boolean = false) {
            val seen = android.shown.filterValues { android.time - it.since >= 100 }.keys.toList()
            if (!android.idle || seen.isEmpty()) return
            if (random.nextInt(4) > 0) seen.random(random).let { note("cleared $it"); android.shown -= it; gone(listOf(it)) }
            else if (seen.size == android.shown.size && (android.summary == null || android.time - android.named >= 100) &&
                !(ended && android.given > savedAt)) {
                unsaved = android.given > savedAt
                note("cleared all")
                gone(seen); if (android.summary != null) gone(open.filterValues { it.first() in android.names }.keys.toList())
                android.shown.clear(); android.summary = null
            }
        }
        private fun read() {
            val threads = open.keys.sorted().shuffled(random).take(if (random.nextInt(4) == 0) 30 else 1)
            note("read $threads")
            threads.forEach { left[it] = android.time }; gone(threads)
            threads.forEach { unseen.seen(it) }
            shade.seen(threads); save()
            pass(0)
        }
        fun run() {
            repeat(40) {
                when (random.nextInt(10)) {
                    in 0..3 -> came(people.shuffled(random).take(if (random.nextInt(4) == 0) people.size else random.nextInt(1, 4)).flatMap { who ->
                        List(if (random.nextInt(3) == 0) random.nextInt(1, 30) else 1) {
                            YoNews(who, "$who/$who/${++sent}", ListKind.entries.random(random), Friend(name = who, color = 0, user = who, request = who[0] == 's'))
                        }
                    }.shuffled(random))
                    in 4..6 -> clear()
                    7 -> read()
                    8 -> if (random.nextInt(3) == 0 && !unsaved) restart("in between")
                }
                pass(random.nextLong(0, listOf(20L, 200L, 1_000L, 5_000L).random(random)))
            }
            pass(30_000)
            note("quiet")
            // One more, for a summary that says what is there now: Android does not tell of what was cleared.
            came(List(1) { YoNews("z", "z/z/${++sent}", ListKind.YO, Friend(name = "z", color = 0, user = "z")) }); pass(30_000)
            val all = open.map { (thread, ids) -> "${ids.size}× $thread" }.sorted()
            for ((thread, shown) in android.shown) assertEquals(thread, open[thread]?.size, shown.kinds.sum())
            val there = android.summary ?: android.shown.values.map { it.line }
            assertEquals("missing, too many", emptyList<String>() to emptyList<String>(), all - there.toSet() to there - all.toSet())
        }
    }

    private companion object { const val LAG = 30L; const val SEEDS = 250 }
}
