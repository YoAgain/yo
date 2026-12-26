package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.YoDevice

class DeviceLimitTest {
    @Test fun aPlaceJustFreedIsSaidToTakeAWhileNotToRemoveAnother() {
        assertEquals(R.string.md_limit_wait, deviceLimitText(3))
        assertEquals(R.string.md_limit_wait, deviceLimitText(15))
        assertEquals(R.string.md_limit_remove_other, deviceLimitText(16))
    }

    /** Also where one can be chosen to go: 13 listed and full is a place just freed, never "the most devices". */
    @Test fun theChoosingPageSaysItToo() {
        assertEquals(R.string.md_limit_wait_or_choose, replaceDeviceText(13))
        assertEquals(R.string.md_limit_wait_or_choose, replaceDeviceText(15))
        assertEquals(R.string.md_limit_message, replaceDeviceText(16))
    }

    /** Before a device is let in: only a full account asks for one to go, never this one, the longest unused first. */
    @Test fun aFullAccountHasOneChosenBeforeLinking() {
        val devices = (1..16).map { YoDevice(it.toUByte(), 0uL, (100 - it).toULong(), "android/1", null) }
        assertNull("room for one more", devicesToChoose(devices.take(15), 3u))
        assertEquals((16 downTo 1).filter { it != 3 }, devicesToChoose(devices, 3u)!!.map { it.number.toInt() })
    }

    /** "New Device Linked" waits for the device: asked for at once, and for as long as its code is good. */
    @Test fun anApprovedDeviceIsAskedForAsLongAsItsCodeIsGood() {
        assertTrue(joinPauses().first() <= 3_000L)
        assertTrue(joinPauses().sum() >= 600_000L)
    }
}
