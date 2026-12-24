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

    /** A phone as Android is: the connection starts only with Yo open, and starts and ends later, on the main thread
     *  ([main]), after the call that asked for it. */
    private inner class Phone(override var proof: WakeProof = WakeProof()) : PushPhone {
        lateinit var ways: PushWays
        override var now = t
        override var inFront = true
        override var pushAppStopped = false
        /** Battery restricted: Android grants the start and refuses the connection as it comes up. */
        var restricted = false
        private inner class Service { var created = false }
        private var service: Service? = null
        private var up: Service? = null
        private val queue = ArrayDeque<() -> Unit>()
        val connectionRuns get() = up != null
        /** The hint on the screen, and how often it was posted since it was last taken away. */
        var hint = false
        var hints = 0
        var lookAt: Long? = null
        var starts = 0

        override fun startConnection(): Boolean {
            if (!inFront) return false
            starts++
            if (service == null) create()
            return true
        }
        private fun create() {
            val new = Service().also { service = it }
            queue += {
                new.created = true
                if (restricted) { end(); ways.connectionRefused() } else { up = new; ways.connectionStarted() }
            }
        }
        private fun end() {
            val old = service ?: return
            service = null
            queue += { if (up === old) up = null; ways.connectionEnded() }
        }
        override fun stopConnection() {
            check(service?.created != false) { "stopped before it was up: Android ends the app" }
            end()
        }
        /** Android ends the connection by itself. */
        fun systemEnds() { if (service?.created == true) end() }
        override fun showConnection() {}
        override fun hint(show: Boolean) { hint = show; if (show) hints++ else hints = 0 }
        override fun lookIn(ms: Long, again: Boolean) { lookAt = now + ms }

        fun step() { queue.removeFirstOrNull()?.invoke() }
        fun main() { repeat(100) { if (queue.isEmpty()) return; step() }; error("the connection starts and ends for ever") }
        fun after(ms: Long) = apply { now += ms }
        fun closed() = apply { inFront = false }
        fun opened() = apply { inFront = true }
        fun lookIfDue() { if (now >= (lookAt ?: return)) { lookAt = null; ways.look() } }
        /** The app's process ends and comes again: Android starts a connection it had anew,
         *  else an event brings the process back, here the hourly check. */
        fun processEnds() {
            queue.clear(); up = null
            val had = service != null
            service = null; ways = PushWays(this)
            if (had) create() else ways.check()
        }
        fun reboots() {
            queue.clear(); up = null; service = null; hint = false; hints = 0; inFront = false
            ways = PushWays(this); ways.begin()
        }
    }
    private fun ways(phone: Phone) = PushWays(phone).also { phone.ways = it }

    /** ntfy chosen, its address taken by the hub, and a wake came through it; then Yo closed. */
    private fun carrying(): Pair<Phone, PushWays> {
        val phone = Phone()
        val ways = ways(phone)
        ways.begin(); ways.endpoint("a"); ways.accepted("a"); ways.woken(); phone.main()
        phone.after(hour).closed()
        return phone to ways
    }

    /** Exactly one way, or the hint; and Status says which. */
    private fun assertWay(way: Way, phone: Phone, ways: PushWays) {
        phone.main()
        assertEquals(way, ways.way.value)
        assertEquals(way == Way.CONNECTION, phone.connectionRuns)
        assertEquals(way == Way.NONE, phone.hint)
        assertEquals(if (way == Way.NONE) 1 else 0, phone.hints)
    }

    @Test fun anAddressTheHubTookIsNoProofAWakeIs() {
        val phone = Phone()
        val ways = ways(phone)
        ways.begin(); ways.endpoint("a"); ways.accepted("a")
        assertWay(Way.CONNECTION, phone, ways)
        phone.closed(); ways.woken()
        assertWay(Way.PUSH, phone, ways)
    }

    @Test fun aWakeProvesOnlyTheAddressTheHubHas() {
        val phone = Phone()
        val ways = ways(phone)
        ways.begin(); ways.endpoint("a"); ways.woken()
        assertWay(Way.CONNECTION, phone, ways)
        ways.accepted("a"); ways.woken(); ways.endpoint("b"); ways.accepted("b")
        assertWay(Way.CONNECTION, phone, ways)
    }

    /** ntfy force-stopped, then Yo opened and closed again with no Yo waiting: Status said "ntfy", nothing woke Yo. */
    @Test fun aStoppedPushAppCarriesNothing() {
        val (phone, ways) = carrying()
        phone.pushAppStopped = true
        phone.opened(); ways.begin(); ways.endpoint("a"); ways.accepted("a")
        assertWay(Way.CONNECTION, phone, ways)
        phone.closed().after(hour); ways.check()
        assertWay(Way.CONNECTION, phone, ways)
        phone.pushAppStopped = false; ways.woken()
        assertWay(Way.PUSH, phone, ways)
    }

    /** Stopped while Yo is closed: the next look asks to open Yo, without waiting for a Yo to be late. */
    @Test fun aPushAppStoppedWhileYoIsClosedAsksToOpenYo() {
        val (phone, ways) = carrying()
        phone.pushAppStopped = true; ways.check()
        assertWay(Way.NONE, phone, ways)
        phone.opened(); ways.begin()
        assertWay(Way.CONNECTION, phone, ways)
    }

    /** Stopped with Yo open, just after a wake: the next Yo shows it, not only one a minute later. */
    @Test fun aPushAppStoppedWithYoOpenIsSeenAtTheNextYo() {
        val (phone, ways) = carrying()
        phone.opened(); ways.begin(); ways.woken()
        phone.pushAppStopped = true; phone.after(20_000); ways.arrived(phone.now)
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
        assertEquals(phone.now - 500 + WakeProof.GRACE, phone.lookAt)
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
        val ways = ways(phone)
        ways.begin()
        assertWay(Way.NONE, phone, ways)
    }

    @Test fun aConnectionAndroidRefusesAtItsStartIsSaid() {
        val phone = Phone()
        val ways = ways(phone)
        phone.restricted = true; ways.begin()
        assertWay(Way.NONE, phone, ways)
        phone.restricted = false; ways.begin()
        assertWay(Way.CONNECTION, phone, ways)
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
        val ways = ways(phone)
        ways.check()
        assertWay(Way.NONE, phone, ways)
    }

    @Test fun aConnectionAndroidStartedAgainIsKnown() {
        val phone = Phone(WakeProof(endpoint = "a", accepted = "a")).closed()
        val ways = ways(phone)
        phone.opened(); ways.begin(); phone.main(); phone.closed(); phone.processEnds()
        assertWay(Way.CONNECTION, phone, phone.ways)
    }

    @Test fun aYoDoesNotStartTheRunningConnectionAgain() {
        val phone = Phone()
        val ways = ways(phone)
        ways.begin(); phone.main(); val starts = phone.starts
        repeat(3) { ways.arrived(phone.now) }
        assertEquals(starts, phone.starts)
    }

    // 4: Status after the process was started anew, before the hub was asked.
    @Test fun aNewProcessKnowsWhatCarries() {
        val (phone, _) = carrying()
        assertWay(Way.PUSH, phone, ways(phone))
        phone.opened(); val ways = ways(phone); ways.begin()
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
        ways.look(); ways.lost(); ways.woken(); phone.main()
        assertFalse(phone.connectionRuns)
        assertFalse(phone.hint)
        phone.opened(); ways.begin(); phone.main()
        assertTrue(phone.connectionRuns)
    }

    // Review of 7743c094, 1: the connection ends later than it is told to.
    @Test fun theProofGoneWhileTheConnectionEndsItIsNeededAgain() {
        for (open in listOf(true, false)) for (event in listOf(PushWays::unavailable, PushWays::lost, PushWays::refused)) {
            val phone = Phone()
            val ways = ways(phone)
            ways.begin(); ways.endpoint("a"); ways.accepted("a"); phone.main()
            phone.inFront = open; ways.woken(); event(ways)
            assertWay(if (open) Way.CONNECTION else Way.NONE, phone, ways)
        }
    }

    @Test fun aConnectionAndroidEndsIsNeededAgain() {
        for (open in listOf(true, false)) {
            val phone = Phone()
            val ways = ways(phone)
            ways.begin(); phone.main(); phone.inFront = open; phone.systemEnds()
            assertWay(if (open) Way.CONNECTION else Way.NONE, phone, ways)
        }
    }

    @Test fun openedAsAndroidEndsItAndSignedOutAtOnce() {
        val phone = Phone()
        val ways = ways(phone)
        ways.begin(); phone.main(); phone.systemEnds()
        ways.begin(); ways.signedOut(); phone.main()
        assertFalse(phone.connectionRuns)
        assertEquals(0, phone.hints)
    }

    @Test fun aWakeBeforeTheConnectionIsUpEndsItOnceItIs() {
        val phone = Phone()
        val ways = ways(phone)
        ways.endpoint("a"); ways.accepted("a"); ways.woken()
        assertWay(Way.PUSH, phone, ways)
    }

    // 2: the hint swiped away.
    @Test fun theHintAsksOnceUntilSomethingWakesYoAgain() {
        val (phone, ways) = carrying()
        ways.lost(); assertWay(Way.NONE, phone, ways)
        phone.hint = false
        repeat(5) { phone.after(hour); ways.check(); ways.arrived(phone.now); ways.endpoint("b$it"); ways.accepted("b$it") }
        assertFalse(phone.hint)
        phone.processEnds(); phone.ways.check()
        assertFalse(phone.hint)
        phone.reboots() // its notifications are gone
        assertWay(Way.NONE, phone, phone.ways)
        phone.opened(); phone.ways.begin(); assertWay(Way.CONNECTION, phone, phone.ways)
        phone.closed(); phone.systemEnds()
        assertWay(Way.NONE, phone, phone.ways)
    }

    // 3: the look while Yo is open.
    @Test fun withYoOpenTheMinuteRunsFromWhenTheYoWasSent() {
        val (phone, ways) = carrying()
        phone.opened(); ways.arrived(phone.now - 45_000)
        assertEquals(phone.now + 15_000, phone.lookAt)
        phone.after(15_000).lookIfDue()
        assertWay(Way.CONNECTION, phone, ways)
    }

    @Test fun openedBeforeTheLookItComesSooner() {
        val (phone, ways) = carrying()
        ways.arrived(phone.now - 40_000)
        assertEquals(phone.now + WakeProof.GRACE, phone.lookAt)
        val found = phone.now
        phone.after(5_000).opened(); ways.begin()
        assertEquals(phone.now + 15_000, phone.lookAt)
        // Closed again before it: the push app has its whole minute.
        phone.after(10_000).closed(); phone.after(5_000).lookIfDue()
        assertEquals(found + WakeProof.GRACE, phone.lookAt)
        assertWay(Way.PUSH, phone, ways)
    }

    /** Any events in any order, the main thread and the clock going on in between: once all is quiet, one way carries,
     *  or the hint was posted once; and no doubt is left over. */
    @Test fun inAnyOrderOneWayCarriesOrTheHintAskedOnce() {
        for (seed in 1..5_000) {
            val random = kotlin.random.Random(seed)
            val phone = Phone()
            ways(phone)
            val events: List<Pair<String, () -> Unit>> = listOf(
                "open" to { phone.opened(); phone.ways.begin() }, "close" to { phone.closed() },
                "woken" to { phone.ways.woken() }, "endpoint a" to { phone.ways.endpoint("a") }, "endpoint b" to { phone.ways.endpoint("b") },
                "accepted" to { phone.proof.endpoint?.let { phone.ways.accepted(it) } }, "refused" to { phone.ways.refused() },
                "lost" to { phone.ways.lost() }, "unavailable" to { phone.ways.unavailable() },
                "yo" to { phone.ways.arrived(phone.now) }, "old yo" to { phone.ways.arrived(phone.now - 45_000) }, "check" to { phone.ways.check() },
                "a minute" to { phone.after(61_000) }, "seconds" to { phone.after(20_000) }, "clock back" to { phone.after(-hour) },
                "look" to { phone.lookIfDue() }, "main" to { phone.step() }, "main all" to { phone.main() },
                "android ends it" to { phone.systemEnds() }, "process ends" to { phone.processEnds() }, "reboot" to { phone.reboots() },
                "restricted" to { phone.restricted = !phone.restricted }, "swiped" to { phone.hint = false },
                "signed out" to { phone.ways.signedOut() },
            )
            val trace = mutableListOf<String>()
            try {
                phone.ways.begin()
                repeat(random.nextInt(1, 40)) { events.random(random).let { (name, event) -> trace += name; event() } }
                phone.main()
                repeat(10) { phone.lookAt?.let { phone.now = maxOf(phone.now, it); phone.lookIfDue(); phone.main() } }
                assertNull(phone.lookAt)
                assertEquals(0L, phone.proof.owedAt)
                val way = phone.ways.way.value
                if (phone.proof.on) {
                    assertEquals(way == Way.PUSH, phone.proof.carries)
                    assertEquals(way == Way.CONNECTION, phone.connectionRuns)
                    assertEquals(if (way == Way.NONE) 1 else 0, phone.hints)
                } else {
                    assertEquals(Way.NONE, way); assertFalse(phone.connectionRuns); assertEquals(0, phone.hints)
                }
            } catch (e: Throwable) { throw AssertionError("seed $seed: ${trace.joinToString()}: ${e.message}", e) }
        }
    }
}
