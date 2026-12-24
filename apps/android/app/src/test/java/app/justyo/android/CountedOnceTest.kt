package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

/** A Yo shown and counted that the core could not save (the phone's storage full) comes from the hub again after a restart. */
class CountedOnceTest {
    @Test fun aYoOfAFullPhoneCountsOnceAlsoAfterARestart() {
        val first = TakenIn()
        assertTrue(first.first("u/u/1")); first.counted("u/u/1")
        assertTrue(first.first("u/u/2")) // saved just then: neither on its bar nor in the count yet
        val second = TakenIn().also { it.restore(first.marks()) }
        assertFalse("counted before", second.first("u/u/1"))
        assertFalse("seen before: no notification", second.handedAgain("u/u/1"))
        assertTrue("not counted yet", second.first("u/u/2"))
        val third = TakenIn().also { it.restore(second.marks()) }
        assertFalse("nor by the one after", third.first("u/u/1"))
    }
    /** Nobody saw it: it is put on its bar again, and notified if that was not yet. */
    @Test fun oneNobodySawIsStillShown() {
        val first = TakenIn(); first.first("u/u/1"); first.counted("u/u/1")
        val second = TakenIn().also { it.restore(first.marks()) }
        assertTrue(second.kept("u/u/1"))
        assertFalse("not counted again", second.first("u/u/1"))
        assertTrue(second.handedAgain("u/u/1"))
    }
    @Test fun anotherAccountBeginsAnew() {
        val taken = TakenIn(); taken.first("a"); taken.counted("a"); taken.clear()
        assertTrue(taken.marks().isEmpty()); assertTrue(taken.first("a"))
    }
    @Test fun onlyTheNewestAreKept() {
        val taken = TakenIn(); repeat(700) { taken.counted("$it") }
        assertEquals(500, taken.marks().size)
        assertFalse(TakenIn().also { it.restore(taken.marks()) }.first("699"))
    }
}
