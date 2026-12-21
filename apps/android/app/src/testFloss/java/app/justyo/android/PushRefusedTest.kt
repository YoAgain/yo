package app.justyo.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.YoException

/** A hub without UnifiedPush answers 400: said, and not tried again and again. Anything else is tried again. */
class PushRefusedTest {
    @Test fun onlyA400IsARefusal() {
        assertTrue(pushRefused(YoException.Refused(400u)))
        assertFalse(pushRefused(YoException.Refused(429u)))
        assertFalse(pushRefused(YoException.Network("timeout")))
    }
}
