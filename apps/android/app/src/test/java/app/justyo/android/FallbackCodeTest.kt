package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.YoException

class FallbackCodeTest {
    @Test fun aFallbackCountsWhatTheInboxPassFailedWith() {
        assertEquals("network", YoWork.fallbackCode(YoException.Network("Could not reach the hub")))
        assertEquals("hubStatus/503", YoWork.fallbackCode(YoException.Refused(503u)))
        assertEquals("protocol", YoWork.fallbackCode(YoException.Protocol("bad envelope")))
        assertEquals("state", YoWork.fallbackCode(YoException.State()))
        assertEquals("save", YoWork.fallbackCode(YoException.Save("disk full")))
        assertEquals("other/IllegalStateException", YoWork.fallbackCode(IllegalStateException("private text")))
    }
    /** The phone's date wrong, so the hub's certificate does not hold: the phone's state, as on iOS, no problem of Yo's. */
    @Test fun aWrongPhoneClockIsExpected() {
        val code = YoWork.fallbackCode(YoException.Clock())
        assertEquals("clock", code)
        assertTrue(CrashReports.noise(code))
    }
    @Test fun skipsOnlyTheExpected() {
        for (code in listOf("network","hubStatus/426","hubStatus/429","hubStatus/502","hubStatus/504","hubStatus/520","pushSyncFailed"))
            assertTrue(code, CrashReports.noise(code))
        for (code in listOf("hubStatus/500","hubStatus/503","hubStatus/521","hubStatus/401","protocol","save"))
            assertFalse(code, CrashReports.noise(code))
    }
}
