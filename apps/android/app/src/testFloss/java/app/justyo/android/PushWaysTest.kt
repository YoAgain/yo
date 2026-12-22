package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Yo keeps its own connection until the push app woke it, and takes it back when wakes stay out (#21). */
class PushWaysTest {
    private val t = 1_800_000_000_000L
    private val hour = 3_600_000L

    /** A phone as Android is: the connection starts only with Yo open. */
    private inner class Phone(override var proof: WakeProof = WakeProof()) : PushPhone {
        override var now = t
        override var inFront = true
        override var connectionRuns = false
        /** Battery restricted: Android refuses the connection even then. */
        var restricted = false
        var hint = false
        var lookAt: Long? = null
        var starts = 0
        override fun startConnection(): Boolean {
            if (!inFront || restricted) return false
            connectionRuns = true; starts++
            return true
        }
        override fun stopConnection() { connectionRuns = false }
        override fun hint(show: Boolean) { hint = show }
        override fun lookIn(ms: Long, again: Boolean) { lookAt = now + ms }
        fun after(ms: Long) = apply { now += ms }
        fun closed() = apply { inFront = false }
        fun opened() = apply { inFront = true }
    }

    /** ntfy chosen, its address taken by the hub, and a wake came through it; then Yo closed. */
    private fun carrying(): Pair<Phone, PushWays> {
        val phone = Phone()
        val ways = PushWays(phone)
        ways.begin(); ways.endpoint("a"); ways.accepted("a"); ways.woken()
        phone.after(hour).closed()
        return phone to ways
    }

    /** Exactly one way, or the hint; and Status says which. */
    private fun assertWay(way: Way, phone: Phone, ways: PushWays) {
        assertEquals(way, ways.way.value)
        assertEquals(way == Way.CONNECTION, phone.connectionRuns)
        assertEquals(way == Way.NONE, phone.hint)
    }

    @Test fun anAddressTheHubTookIsNoProofAWakeIs() {
        val phone = Phone()
        val ways = PushWays(phone)
        ways.begin(); ways.endpoint("a"); ways.accepted("a")
        assertWay(Way.CONNECTION, phone, ways)
        phone.closed(); ways.woken()
        assertWay(Way.PUSH, phone, ways)
    }

    @Test fun aWakeProvesOnlyTheAddressTheHubHas() {
        val phone = Phone()
        val ways = PushWays(phone)
        ways.begin(); ways.endpoint("a"); ways.woken()
        assertWay(Way.CONNECTION, phone, ways)
        ways.accepted("a"); ways.woken(); ways.endpoint("b"); ways.accepted("b")
        assertWay(Way.CONNECTION, phone, ways)
    }

    @Test fun theSameAddressAgainKeepsItsProof() {
        val (phone, ways) = carrying()
        phone.opened(); ways.begin(); ways.endpoint("a"); ways.accepted("a")
        assertWay(Way.PUSH, phone, ways)
    }

    @Test fun aYoItsWakeBroughtChangesNothing() {
        val (phone, ways) = carrying()
        ways.woken(); val sent = phone.now - 1_000; phone.after(1_500); ways.arrived(sent)
        // Woken, but fetched only later; a sender's clock ahead; a Yo that waited on its sender's phone.
        ways.arrived(phone.now + 300_000); ways.arrived(phone.now - 9_000_000)
        phone.after(hour); ways.arrived(sent)
        assertNull(phone.lookAt)
        assertWay(Way.PUSH, phone, ways)
    }

    @Test fun aYoWithoutItsWakeHasAMinute() {
        val (phone, ways) = carrying()
        phone.opened(); ways.arrived(phone.now - 500)
        assertWay(Way.PUSH, phone, ways)
        assertEquals(phone.now + WakeProof.GRACE, phone.lookAt)
        phone.after(1_000); ways.woken(); phone.after(WakeProof.GRACE); ways.look()
        assertWay(Way.PUSH, phone, ways)
        phone.after(hour); ways.arrived(phone.now - 500); phone.after(WakeProof.GRACE); ways.look()
        assertWay(Way.CONNECTION, phone, ways)
    }

    @Test fun foundClosedAMinuteLaterTheHintAsks() {
        val (phone, ways) = carrying()
        ways.arrived(phone.now - hour / 2)
        assertWay(Way.PUSH, phone, ways) // a phone just online again: the push app may be a moment behind
        phone.after(WakeProof.GRACE); ways.look()
        assertWay(Way.NONE, phone, ways)
        ways.woken()
        assertWay(Way.PUSH, phone, ways)
    }

    // Review of 016be475, 1: the phone's clock.
    @Test fun theClockSetBackWithinTheMinuteOnlyPutsItOff() {
        val (phone, ways) = carrying()
        ways.arrived(phone.now); phone.after(WakeProof.GRACE - hour); ways.look()
        assertEquals(phone.now + WakeProof.GRACE, phone.lookAt)
        phone.after(WakeProof.GRACE); ways.look()
        assertWay(Way.NONE, phone, ways)
    }

    @Test fun aWakeByAClockThatWasAheadHidesNoLaterYo() {
        val (phone, ways) = carrying()
        phone.after(48 * hour); ways.woken(); phone.after(-47 * hour)
        ways.arrived(phone.now - 500); phone.after(WakeProof.GRACE); ways.look()
        assertWay(Way.NONE, phone, ways)
    }

    // 2: Yo opened between a missed Yo and the look a minute later.
    @Test fun openedAfterAMissedYoTheConnectionStartsAtOnce() {
        val (phone, ways) = carrying()
        ways.arrived(phone.now - hour / 2); phone.after(5_000).opened(); ways.begin()
        assertWay(Way.CONNECTION, phone, ways)
        phone.after(10_000).closed(); phone.after(WakeProof.GRACE); ways.look()
        assertWay(Way.CONNECTION, phone, ways)
    }

    // 3: every start Android refuses is said.
    @Test fun aNewAddressWithYoClosedAsksToOpenIt() {
        val (phone, ways) = carrying()
        ways.endpoint("b")
        assertWay(Way.NONE, phone, ways)
        phone.opened(); ways.begin()
        assertWay(Way.CONNECTION, phone, ways)
    }

    @Test fun aRestartWithoutAConnectionAsksToOpenYo() {
        val phone = Phone(WakeProof(endpoint = "a", accepted = "a")).closed()
        val ways = PushWays(phone)
        ways.begin()
        assertWay(Way.NONE, phone, ways)
    }

    @Test fun aConnectionAndroidRefusesAtItsStartIsSaid() {
        val phone = Phone()
        val ways = PushWays(phone)
        ways.begin(); phone.connectionRuns = false; ways.connectionEnded(refused = true)
        assertWay(Way.NONE, phone, ways)
        phone.restricted = true; ways.begin()
        assertWay(Way.NONE, phone, ways)
    }

    @Test fun thePushAppUnavailableOrGoneAsksToOpenYo() {
        for (event in listOf(PushWays::unavailable, PushWays::lost)) {
            val (phone, ways) = carrying()
            event(ways)
            assertWay(Way.NONE, phone, ways)
        }
    }

    @Test fun theHourlyCheckWithNothingRunningAsksToOpenYo() {
        val phone = Phone(WakeProof(endpoint = "a", accepted = "a")).closed()
        val ways = PushWays(phone)
        ways.check()
        assertWay(Way.NONE, phone, ways)
    }

    @Test fun aConnectionAndroidStartedAgainIsKnown() {
        val phone = Phone(WakeProof(endpoint = "a", accepted = "a")).closed()
        val ways = PushWays(phone)
        ways.check(); phone.connectionRuns = true; ways.check()
        assertWay(Way.CONNECTION, phone, ways)
    }

    @Test fun aYoDoesNotStartTheRunningConnectionAgain() {
        val phone = Phone()
        val ways = PushWays(phone)
        ways.begin(); val starts = phone.starts
        repeat(3) { ways.arrived(phone.now) }
        assertEquals(starts, phone.starts)
    }

    // 4: Status after the process was started anew, before the hub was asked.
    @Test fun aNewProcessKnowsWhatCarries() {
        val (phone, _) = carrying()
        assertWay(Way.PUSH, phone, PushWays(phone))
        phone.opened(); val ways = PushWays(phone); ways.begin()
        assertWay(Way.PUSH, phone, ways)
    }

    @Test fun theHubRefusingAProvenAddressBringsTheConnectionBack() {
        val (phone, ways) = carrying()
        phone.opened(); ways.refused()
        assertWay(Way.CONNECTION, phone, ways)
    }

    @Test fun signedOutNothingRunsOrAsks() {
        val (phone, ways) = carrying()
        ways.signedOut()
        ways.look(); ways.lost(); ways.woken(); ways.connectionEnded(refused = true)
        assertFalse(phone.connectionRuns)
        assertFalse(phone.hint)
        phone.opened(); ways.begin()
        assertTrue(phone.connectionRuns)
    }
}
