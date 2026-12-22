package app.justyo.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.ListKind

/** Many Yos at once (#54): what is notified, how often it sounds, and what stays away. */
class YoShadeTest {
    /** Android: has what it was given a moment later, never more than 50, no update past five a second. */
    private class Android : Shade {
        class Shown(val ids: List<String>, val kinds: List<ListKind>, val request: Boolean, val first: String, val line: String)
        var time = 100_000L
        val shown = LinkedHashMap<String, Shown>()
        var summary: List<String>? = null
        var sounds = 0
        val posts = ArrayList<String>()
        var dropped = 0
        private val later = ArrayList<Pair<Long, () -> Unit>>()
        private var between = 0.0
        private var last = 0L
        /** On their way: they count at once, one taken away still does. */
        private val coming = HashSet<String>()

        fun run(until: Long) {
            time = until
            val due = later.filter { it.first <= time }; later.removeAll(due); due.forEach { it.second() }
        }
        override fun standing() = Standing(shown.map { (thread, s) -> YoTalk(thread, s.request).apply {
            ids += s.ids; kinds += s.kinds; first = s.first; line = s.line; last = ids.maxOf(YoShade::sentAt)
        } }, summary != null, 0)
        override fun line(talk: YoTalk) = "${talk.kinds.size}× ${talk.thread}"
        override fun post(talk: YoTalk, rings: Boolean) {
            posts += talk.thread
            if (rings) sounds++
            val new = Shown(talk.ids.toList(), talk.kinds.toList(), talk.request, talk.first, talk.line)
            if (talk.thread in shown) {
                if (!mayUpdate()) return
            } else if ((shown.keys + coming).size + (if (summary != null) 1 else 0) >= YoShade.ANDROID) { dropped++; return }
            if (talk.thread !in shown) mayUpdate(update = false)
            coming += talk.thread
            later += time + LAG to { shown[talk.thread] = new; coming -= talk.thread }
        }
        override fun cancel(thread: String) { later += time + LAG to { shown -= thread } }
        override fun summary(talks: List<YoTalk>) {
            val lines = talks.map { it.line }.ifEmpty { null }
            if (summary != null && lines != null && !mayUpdate()) return
            later += time + LAG to { summary = lines }
        }
        /** Android's mean time between an app's posts. */
        private fun mayUpdate(update: Boolean = true): Boolean {
            val mean = 0.7 * between + 0.3 * (time - last) / 1000.0
            if (update && mean < 0.2) { dropped++; return false }
            between = mean; last = time
            return true
        }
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
    private fun count(thread: String) = android.shown[thread]?.kinds?.size
    private fun restart() { val saved = JSONObject(shade.save().toString()); shade = YoShade(android) { android.time }; shade.restore(saved) }

    @Test fun oneYoSoundsAtOnceAndNothingFollows() {
        came(yos("mia"))
        assertNull(shade.step())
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
        assertEquals(mapOf("mia" to 1), android.shown.mapValues { it.value.kinds.size }); assertNull(android.summary)
    }

    private companion object { const val LAG = 30L }
}
