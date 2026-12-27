package app.justyo.android

import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.*

class RemovedDevicesTest {
    private val phone = YoDevice(2u, 2uL, 0uL, "android/1", null)
    private val tablet = YoDevice(3u, 3uL, 0uL, "android/1", null)
    private val all = listOf(phone, tablet)
    private var kept: String? = null
    private val said = mutableListOf<String>()
    private var retry: (() -> Unit)? = null
    private val tried = mutableListOf<UByte>()
    private val rests = mutableListOf<Long>()
    /** Without a connection: only being woken ends the pause. */
    private var untilWoken = false

    /** Until all is through. */
    private suspend fun CoroutineScope.settled() { while (true) coroutineContext.job.children.firstOrNull()?.join() ?: return }

    private fun removed(scope: CoroutineScope, take: suspend (YoRemoval) -> YoTakenOut?) = RemovedDevices(scope,
        take = { tried += it.number; take(it) }, read = { kept }, write = { kept = it },
        say = { failed, again -> said += failed.removal.name; retry = again }, unsay = { said.clear() }, wentOut = {},
        rest = { ms, woken -> rests += ms; if (untilWoken) woken() })

    /** Two tapped at once: both off the list at the tap, taken out one after the other, no old list brings one back. */
    @Test fun severalGoOneAfterTheOther() = runBlocking {
        var under = 0
        val devices = removed(this) { under++; assertEquals(1, under); delay(20); under--; YoTakenOut.Gone }
        // Not opened before: as right after a sign-in.
        devices.remove("me", phone, "PHONE"); devices.remove("me", tablet, "TABLET")
        assertTrue(devices.shown(all).isEmpty())
        settled()
        assertEquals(listOf<UByte>(2u, 3u), tried)
        assertTrue(devices.shown(all).isEmpty())
        assertNull(kept); assertTrue(said.isEmpty())
    }

    /** No connection: under way for as long as it takes and said so, no failure; in front again it is tried at once. */
    @Test fun withoutAConnectionItIsStillUnderWay() = runBlocking {
        var reached = false
        untilWoken = true
        val devices = removed(this) { if (reached) YoTakenOut.Gone else YoTakenOut.Unknown }
        devices.open("me"); devices.remove("me", phone, "PHONE")
        while (rests.isEmpty()) yield()
        assertEquals(listOf("PHONE"), devices.waiting())
        assertTrue(said.isEmpty() && devices.shown(all) == listOf(tablet))
        reached = true
        devices.open("me"); settled()
        assertTrue(devices.waiting().isEmpty()); assertNull(kept)
    }

    /** The hub still has it: back on the list and told until seen, also after a restart; a tap on it tries again. */
    @Test fun oneThatStaysIsTold() = runBlocking {
        var taken: YoTakenOut = YoTakenOut.Listed(ProductProblem.FAILED)
        val devices = removed(this) { taken }
        devices.open("me"); devices.remove("me", phone, "PHONE"); settled()
        assertEquals(4, tried.size); assertEquals(listOf(1_000L, 3_000L, 8_000L), rests)
        assertEquals(listOf("PHONE"), said.distinct())
        assertTrue(devices.shown(all) == all && devices.failed(phone) && !devices.failed(tablet))

        said.clear()
        val again = removed(this) { taken }
        again.open("me"); settled()
        assertEquals("told after a restart", listOf("PHONE"), said)
        assertEquals("not tried by itself", 4, tried.size)
        taken = YoTakenOut.Gone
        retry!!(); settled()
        assertTrue(said.isEmpty()); assertNull(again.seen()); assertNull(kept)
        assertEquals(listOf(tablet), again.shown(all))
    }

    /** Ended in the middle: it goes on with the next start. Signed out, nothing of it is left for the next account. */
    @Test fun itGoesOnWithTheNextStart() = runBlocking {
        val first = removed(this) { awaitCancellation() }
        first.open("me"); first.remove("me", phone, "PHONE"); while (tried.isEmpty()) yield()
        val left = kept
        first.close()
        assertNull(kept)
        kept = left
        val other = removed(this) { YoTakenOut.Gone }
        other.open("somebody"); settled()
        assertEquals(1, tried.size)
        val next = removed(this) { YoTakenOut.Gone }
        next.open("me"); assertEquals(listOf(tablet), next.shown(all)); settled()
        assertEquals(2, tried.size); assertNull(kept)
    }
}
