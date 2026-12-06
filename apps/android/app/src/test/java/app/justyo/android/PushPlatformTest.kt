package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test

class PushPlatformTest {
    @Test fun platformMatchesFlavor() {
        val expected: UByte = if (BuildConfig.FLOSS) 4u else 3u
        assertEquals(expected, Push.PLATFORM)
    }
}
