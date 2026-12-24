package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class EachOneTest {
    @Test fun oneThatFailsHoldsNoneOfTheOthersBack() {
        val went = mutableListOf<Int>()
        val told = assertThrows(IllegalStateException::class.java) {
            runBlocking { eachOne(listOf(1, 2, 3, 4)) { if (it % 2 == 0) error("no $it") else went += it } }
        }
        assertEquals(listOf(1, 3), went)
        assertEquals("no 2", told.message)
    }

    @Test fun calledOffItEnds() {
        val asked = mutableListOf<Int>()
        assertThrows(CancellationException::class.java) {
            runBlocking { eachOne(listOf(1, 2)) { asked += it; throw CancellationException() } }
        }
        assertEquals(listOf(1), asked)
    }
}
