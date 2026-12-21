package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test

class DeviceLimitTest {
    @Test fun aPlaceJustFreedIsSaidToTakeAWhileNotToRemoveAnother() {
        assertEquals(R.string.md_limit_wait, deviceLimitText(3))
        assertEquals(R.string.md_limit_wait, deviceLimitText(15))
        assertEquals(R.string.md_limit_remove_other, deviceLimitText(16))
    }
}
