package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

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

    /** "New Device Linked" waits for the device: asked for at once, and for as long as its code is good. */
    @Test fun anApprovedDeviceIsAskedForAsLongAsItsCodeIsGood() {
        assertTrue(joinPauses().first() <= 3_000L)
        assertTrue(joinPauses().sum() >= 600_000L)
    }
}
