package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Yo keeps its own connection until the push app woke it, and takes it back when wakes stay out (#21). */
class WakeProofTest {
    private val t = 1_800_000_000_000L
    private val taken = WakeProof(endpoint = "a", accepted = "a")
    private val carrying = taken.woken(t)

    @Test fun anAddressTheHubTookIsNoProof() {
        assertFalse(taken.carries)
        assertTrue(taken.woken(t).carries)
    }

    @Test fun aWakeProvesOnlyTheAddressTheHubHas() {
        assertFalse(WakeProof(endpoint = "b", accepted = "a").woken(t).carries)
        assertFalse(WakeProof(endpoint = "a").woken(t).carries)
        // Registered anew (the subscription was deleted in ntfy): the old address's wakes say nothing of the new one.
        assertFalse(carrying.copy(endpoint = "b", accepted = "b").carries)
    }

    @Test fun aYoWithoutItsWakeIsLateAfterAMinute() {
        val came = carrying.arrived(sentAt = t + 600_000, now = t + 600_500)
        assertFalse(came.late(t + 601_000))
        assertTrue(came.late(t + 600_500 + WakeProof.GRACE))
        assertFalse(came.doubted().carries)
        assertFalse(came.woken(t + 602_000).late(t + 900_000))
    }

    @Test fun aYoFoundLongAfterItWasSentIsLateAtOnce() {
        assertTrue(carrying.arrived(sentAt = t + 600_000, now = t + 1_200_000).late(t + 1_200_000))
        // The first one counts: a later Yo does not put the minute off.
        val two = carrying.arrived(t + 600_000, t + 600_500).arrived(t + 650_000, t + 650_500)
        assertTrue(two.late(t + 661_000))
    }

    @Test fun aYoItsWakeBroughtIsNotLate() {
        assertEquals(carrying, carrying.arrived(sentAt = t - 1_000, now = t + 1_500))
        // Woken, but fetched only later (no network just then).
        assertEquals(carrying, carrying.arrived(sentAt = t - 1_000, now = t + 1_800_000))
        // Its sender's clock runs ahead, or it waited on the sender's phone: a wake just now is its own.
        assertEquals(carrying, carrying.arrived(sentAt = t + 300_000, now = t + 1_500))
        assertEquals(carrying, carrying.arrived(sentAt = t - 9_000_000, now = t + 1_500))
    }

    @Test fun withoutProofNothingIsOwed() {
        assertEquals(taken, taken.arrived(sentAt = t, now = t + 600_000))
        assertEquals(WakeProof(), WakeProof().arrived(sentAt = t, now = t))
    }
}
