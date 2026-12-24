package app.justyo.android

import android.os.SystemClock
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Which taps go nowhere after the bars changed place: only those that meet another person than stood there. */
class BarTapLockTest {
    private fun bars(vararg keys: String) = keys.associateWith { 1 }
    private fun places(vararg keys: String) = keys.mapIndexed { i, key -> BarTapLock.Place(key, i * 89, i * 89 + 89) }

    @Test fun `only another person under the finger is locked`() {
        val lock = BarTapLock()
        lock.update(bars("ANNA", "BEN", "CLEO"), emptyList())
        assertFalse("nothing moved", lock.locked("ANNA", 20f))
        assertTrue(lock.update(bars("CLEO", "ANNA", "BEN"), places("ANNA", "BEN", "CLEO")))
        assertFalse("the finger came down on ANNA before the change", lock.locked("ANNA", 20f))
        assertTrue("ANNA stood where CLEO is now", lock.locked("CLEO", 20f))
        assertTrue("BEN stood there", lock.locked("ANNA", 100f))
        assertTrue("nobody stood there", lock.locked("BEN", 400f))
        SystemClock.now += 499
        assertTrue(lock.locked("CLEO", 20f))
        SystemClock.now += 1
        assertFalse("over after half a second", lock.locked("CLEO", 20f))
    }

    @Test fun `without a finger each bar that moved waits`() {
        val lock = BarTapLock()
        lock.update(bars("ANNA", "BEN", "CLEO"), emptyList())
        lock.update(bars("ANNA", "CLEO", "BEN"), places("ANNA", "BEN", "CLEO"))
        assertFalse(lock.locked("ANNA", null))
        assertTrue(lock.locked("BEN", null) && lock.locked("CLEO", null))
    }

    @Test fun `twice within half a second both count`() {
        val lock = BarTapLock()
        lock.update(bars("ANNA", "BEN", "CLEO"), emptyList())
        lock.update(bars("BEN", "ANNA", "CLEO"), places("ANNA", "BEN", "CLEO"))
        SystemClock.now += 300
        lock.update(bars("ANNA", "BEN", "CLEO"), places("BEN", "ANNA", "CLEO"))
        assertTrue("BEN stood there in between", lock.locked("ANNA", 20f))
        assertFalse("CLEO all the time", lock.locked("CLEO", 200f))
        SystemClock.now += 200
        assertTrue("the second still counts", lock.locked("ANNA", 20f))
        SystemClock.now += 300
        assertFalse(lock.locked("ANNA", 20f))
    }
}
