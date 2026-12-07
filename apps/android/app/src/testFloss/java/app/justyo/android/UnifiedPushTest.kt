package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The hub's UnifiedPush wake and token (spec 4.2). */
class UnifiedPushTest {
    @Test fun urgencyComesFromTheHubsOpenedWake() {
        assertTrue(unifiedPushUrgent("""{"yo":1,"urgent":true}""".toByteArray(), decrypted = true))
        assertFalse(unifiedPushUrgent("""{"yo":1,"urgent":false}""".toByteArray(), decrypted = true))
        assertTrue(unifiedPushUrgent("anything".toByteArray(), decrypted = true))
        // Not the hub's (it did not open with the Web Push keys): it fetches, but never as urgent.
        assertFalse(unifiedPushUrgent("""{"yo":1,"urgent":true}""".toByteArray(), decrypted = false))
    }

    @Test fun theTokenIsEndpointKeyAndAuth() {
        assertEquals("https://ntfy.sh/up1?up=1 BKEY AUTH", unifiedPushToken("https://ntfy.sh/up1?up=1", "BKEY", "AUTH"))
        assertNull(unifiedPushToken("https://ntfy.sh/up1", null, "AUTH"))
        assertNull(unifiedPushToken("https://ntfy.sh/up1", "BKEY", ""))
        assertNull(unifiedPushToken("https://ntfy.sh/a b", "BKEY", "AUTH"))
    }
}
