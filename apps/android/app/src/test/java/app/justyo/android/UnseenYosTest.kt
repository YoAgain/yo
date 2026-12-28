package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.ListKind

/** The Yos nobody saw yet outlive the process (#54): on the bars again after a restart, until seen, never twice. */
class UnseenYosTest {
    private fun yo(target: String, at: Long) = UnseenYo("$target/mia/$at", target, "mia", at, ListKind.YO, "Mia")
    private fun of(vararg yos: UnseenYo) = UnseenYos().apply { yos.forEach(::add) }
    /** What the next process reads: the app was killed. */
    private fun UnseenYos.killed() = UnseenYos().also { it.restore(all()) }

    @Test fun killedBeforeAnyoneLookedTheyAreAllThere() {
        val yos = of(yo("a", 1), yo("a", 2), yo("b", 3)).killed()
        assertEquals(listOf(1L, 2L, 3L), yos.all().map { it.at })
    }

    @Test fun aGlimpseAtTheStartLeavesThem() {
        val yos = of(yo("a", 1))
        assertEquals("looked at again when they may be seen", 1_000L, yos.onScreen(0, setOf("a")).next)
        assertFalse(yos.onScreen(999, setOf("a")).changed)
        assertEquals(1, yos.killed().all().size)
        yos.onScreen(1_000, emptySet())
        assertFalse("the second starts over", yos.onScreen(1_500, setOf("a")).changed)
        assertFalse(yos.onScreen(2_499, setOf("a")).changed)
        assertTrue(yos.onScreen(2_500, setOf("a")).changed)
    }

    @Test fun seenOnceTheyNeverComeAgain() {
        val yos = of(yo("a", 1), yo("a", 2), yo("b", 3))
        yos.onScreen(0, setOf("a"))
        val seen = yos.onScreen(1_000, setOf("a"))
        assertTrue(seen.changed)
        assertNull(seen.next)
        assertEquals("one below the fold waits", listOf("b"), yos.killed().all().map { it.target })
    }

    @Test fun oneThatComesWhileItsBarIsShownHasItsOwnSecond() {
        val yos = of(yo("a", 1))
        yos.onScreen(0, setOf("a"))
        yos.add(yo("a", 2))
        yos.onScreen(900, setOf("a"))
        assertEquals(1_900L, yos.onScreen(1_000, setOf("a")).next)
        assertEquals(listOf(2L), yos.all().map { it.at })
    }

    /** Its notification, here and on the other devices, goes with the last of a bar's Yos, never before. */
    @Test fun aBarIsDoneWithTheLastOfItsYos() {
        val yos = of(yo("a", 1), yo("b", 1))
        yos.onScreen(0, setOf("a", "b"))
        yos.add(yo("a", 2))
        assertEquals("b done, a still has one", setOf("b"), yos.onScreen(1_000, setOf("a", "b")).done)
        assertEquals(setOf("a"), yos.targets())
        assertEquals(setOf("a"), yos.onScreen(2_000, setOf("a", "b")).done)
        assertEquals(emptySet<String>(), yos.targets())
    }

    /** Covered (Settings, the camera, the viewer) or below the fold: nothing of a bar is seen, however long. */
    @Test fun aCoveredBarIsNeverDone() {
        val yos = of(yo("a", 1), yo("b", 1))
        yos.onScreen(0, emptySet())
        assertEquals(emptySet<String>(), yos.onScreen(60_000, setOf("b")).done)
        assertEquals(setOf("b"), yos.onScreen(61_000, setOf("b")).done)
        assertEquals(setOf("a"), yos.killed().targets())
    }

    /** Opening a photo tells of the Yos up to it; one that came while the viewer covered the list still waits. */
    @Test fun anOpenedPhotoLeavesALaterYo() {
        val yos = of(yo("a", 1), yo("a", 2), yo("a", 3))
        assertTrue(yos.seen("a", 2))
        assertEquals(setOf("a"), yos.targets())
        assertEquals(listOf(3L), yos.killed().all().map { it.at })
    }

    @Test fun theSameYoCountsOnce() {
        val yos = of(yo("a", 1), yo("a", 1)).killed()
        yos.add(yo("a", 1))
        assertEquals(1, yos.all().size)
    }

    /** Sync Read (#34): another device showed the thread through a message; a later one still waits here. */
    @Test fun seenOnAnotherDeviceTheyGoUpToThatMessage() {
        val yos = of(yo("a", 1), yo("a", 2), yo("a", 3), yo("b", 1))
        assertTrue(yos.seen("a", 2))
        assertFalse(yos.seen("a", 2))
        assertEquals(listOf("a/mia/3", "b/mia/1"), yos.killed().all().map { it.id })
        assertTrue(yos.seen("a"))
        assertEquals(listOf("b"), yos.all().map { it.target })
    }

    @Test fun ofVeryManyTheNewestStay() {
        val yos = UnseenYos()
        for (at in 1L..600L) yos.add(yo("a", at))
        assertEquals(500, yos.all().size)
        assertEquals(600L, yos.all().last().at)
    }

    /** Yo ended before anybody looked: a friend's Yos stay on their bar, however many another sent after them. */
    @Test fun manyOfAnotherTakeNobodysPlace() {
        val yos = of(yo("mia", 1), yo("mia", 2), yo("group:g", 3))
        for (at in 4L..5_000L) yos.add(yo("many", at))
        assertEquals(setOf("mia", "group:g", "many"), yos.killed().targets())
        assertEquals("the newest of each", listOf(2L, 3L, 5_000L), yos.killed().all().groupBy { it.target }.values.map { it.last().at }.sorted())
        assertEquals("no more is saved for it", 500, yos.all().size)
    }

    /** The bar says how many: those not kept one by one are counted, also after a second restart. */
    @Test fun ofVeryManyEachIsCounted() {
        val yos = of(yo("mia", 1), yo("mia", 2))
        for (at in 1L..3_000L) yos.add(yo("many", at))
        val again = UnseenYos().also { it.restore(yos.all().map { yo -> UnseenYo.from(org.json.JSONObject(yo.json().toString())) }) }
        again.add(yo("many", 3_001))
        fun count(target: String) = again.all().filter { it.target == target }.sumOf { 1 + it.more }
        assertEquals(2, count("mia")); assertEquals(3_001, count("many"))
        for (at in 4_000L..20_000L) again.add(yo("many", at))
        assertEquals("the start stays short", UnseenYos.COUNTED + 498, count("many"))
        assertTrue(again.seen("many"))
        assertEquals(setOf("mia"), again.targets())
    }

    /** A large group, one Yo of each member: its own oldest go. With more bars than places each keeps its newest. */
    @Test fun theNewestOfEachBarStays() {
        val yos = of(yo("mia", 1))
        for (at in 1L..800L) yos.add(yo("group:g", at).copy(user = "member $at"))
        assertEquals(500, yos.all().size)
        assertEquals(setOf("mia", "group:g"), yos.targets())
        assertEquals(800L, yos.all().last().at)
        for (at in 1L..700L) yos.add(yo("friend $at", at))
        assertEquals("one of each", 702, yos.all().size)
        assertEquals(702, yos.killed().targets().size)
    }

    /** A group left here, on another device, or this account taken out of it: its bar is gone, its Yos wait for nobody. */
    @Test fun withoutABarNobodyWaitsForThem() {
        val mia = Friend(name = "Mia", color = 0, user = "a"); val group = Friend(name = "Team", color = 1, group = "g")
        val yos = of(yo("a", 1), yo("group:g", 2))
        assertEquals(emptySet<String>(), yos.withoutBar(listOf(mia, group)))
        assertEquals("left", setOf("group:g"), yos.withoutBar(listOf(mia)))
        assertEquals("blocked", setOf("a"), yos.withoutBar(listOf(mia.copy(blocked = true), group)))
    }
}
