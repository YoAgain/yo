package app.justyo.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The hub's UnifiedPush wake (spec 4.2): urgent unless it says otherwise. */
class UnifiedPushTest {
    @Test fun urgencyComesFromTheHubsWake() {
        assertTrue(unifiedPushUrgent("""{"yo":1,"urgent":true}""".toByteArray()))
        assertFalse(unifiedPushUrgent("""{"yo":1,"urgent":false}""".toByteArray()))
        assertTrue(unifiedPushUrgent("anything".toByteArray()))
        assertTrue(unifiedPushUrgent(byteArrayOf(-1, -2, 0)))
    }
}
