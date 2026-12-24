package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** With a number made for it. */
internal fun UnsentYos.add(target: String, tap: String?, offline: Boolean = false, phone: Boolean = false) =
    add(target, tap ?: java.util.UUID.randomUUID().toString(), tap, offline, phone)
internal fun UnsentYos.done(target: String) = begin(target, tapped = true)?.let { done(target, it) }

/** The Yos kept here go once each, wherever Yo ends, whoever stops the try, and however many try at once. The steps are
 *  the app's (`Repository.sendNow` with `kept`), its core a stand-in that saves a number with the Yo in one write. */
class UnsentYosTest {
    private class Ended : Error()
    private enum class Cut { Stopped, Ended }
    private enum class Hub { Takes, Away, Refuses, Unknown }

    private class Disk : Secrets {
        val files = mutableMapOf<String, ByteArray>()
        override fun read(name: String) = files[name]
        var full = false
        override fun write(name: String, value: ByteArray) { if (full) throw java.io.IOException("ENOSPC"); files[name] = value }
        override fun delete(name: String) { files.remove(name) }
        override fun names() = files.keys.toList()
        /** The core's outbox: the numbers in it, or that were. */
        val sent = mutableListOf<String>()
        var time = 1_000_000_000L
        fun kept() = UnsentYos(this, clock = { time }) {}.also { it.load() }
    }
    /** The app since it started: what it holds in memory. [cutAt]: that step is its last. */
    private class App(val disk: Disk, var hub: Hub, var cutAt: Int = -1, val cut: Cut = Cut.Ended) {
        val unsent = disk.kept()
        val lock = Mutex()
        var steps = 0
        val said = mutableListOf<String>()
        fun step() { if (steps++ == cutAt) throw if (cut == Cut.Ended) Ended() else CancellationException() }

        suspend fun sendNow(tapped: Boolean) = lock.withLock {
            step() // stopped as it waited for the lock
            val number = unsent.begin(TO, tapped) ?: return@withLock
            step()
            when (hub) {
                Hub.Takes -> {
                    synchronized(disk) { if (number !in disk.sent) disk.sent += number }
                    if (cut == Cut.Ended) step() // not to be stopped here: nothing waits
                    unsent.done(TO); step()
                }
                Hub.Away -> { unsent.stays(TO, offline = true, tapped); step() }
                Hub.Refuses -> { unsent.stays(TO, offline = false, tapped); said += "Not Sent"; step() }
                Hub.Unknown -> { unsent.done(TO); said += "Not on Yo"; step() }
            }
        }
        suspend fun again(tapped: Boolean) = unsent.sendAgain(TO, tapped) { sendNow(tapped) }
    }

    private fun three(offline: Boolean = true) = Disk().also { disk -> repeat(3) { disk.kept().add(TO, null, offline) } }

    @Test fun eachGoesOnceWhereverItIsCut() {
        for (cut in Cut.entries) for (tapped in listOf(false, true)) for (first in listOf(Hub.Takes, Hub.Away)) {
            var at = 0
            while (true) {
                val disk = three(offline = !tapped)
                val app = App(disk, first, at, cut)
                val whole = runBlocking { try { app.again(tapped); true } catch (_: Ended) { false } catch (_: CancellationException) { false } }
                if (whole && app.steps <= at) break
                // What is not with the core is kept, on disk as in memory, and one with both has one number.
                assertTrue("$cut at $at, $tapped, $first: ${disk.sent.size} and ${disk.kept().count(TO)}", disk.sent.size + disk.kept().count(TO) >= 3)
                // Yo ended: from the disk. Stopped: the same app goes on.
                val next = if (cut == Cut.Ended) App(disk, Hub.Takes) else app.also { it.hub = Hub.Takes; it.cutAt = -1 }
                runBlocking { repeat(2) { next.again(tapped = true) } }
                assertEquals("$cut at $at, $tapped, $first", 3, disk.sent.size)
                assertEquals(0, disk.kept().count(TO))
                at++
            }
            assertTrue("steps on the way: $at", at >= 3)
        }
    }

    /** The loop, a tap on the bar and one on the banner at the same time. */
    @Test fun manyAtOnceSendEachOnce() = runBlocking {
        repeat(50) {
            val disk = three()
            val app = App(disk, Hub.Takes)
            listOf(false, true, true, false).map { tapped -> async(Dispatchers.IO) { app.again(tapped) } }.awaitAll()
            assertEquals(3, disk.sent.size)
            assertEquals(0, disk.kept().count(TO))
        }
    }

    /** One tapped while the others go: it stays for its own try. */
    @Test fun oneMoreMeanwhileIsNotLost() = runBlocking {
        val disk = three()
        val app = App(disk, Hub.Takes)
        var more = true
        app.unsent.sendAgain(TO, false) { if (more) { more = false; app.unsent.add(TO, null, offline = true) }; app.sendNow(false) }
        app.again(false)
        assertEquals(4, disk.sent.size)
    }

    @Test fun refusedItWaitsForATapAndSaysSo() = runBlocking {
        val disk = three()
        val app = App(disk, Hub.Refuses)
        app.again(false)
        assertEquals(listOf("Not Sent"), app.said) // the others are not refused one by one
        assertTrue(app.unsent.waits(TO) && app.unsent.offline().isEmpty() && disk.kept().waits(TO))
        assertNull("never by itself", app.unsent.begin(TO, tapped = false))
        // Tapped without a network it waits for that, and goes by itself.
        app.hub = Hub.Away; app.again(true)
        assertEquals(listOf(TO), disk.kept().offline())
        app.hub = Hub.Takes; app.again(false)
        assertEquals(3, disk.sent.size)
    }

    @Test fun withAReasonOfItsOwnItIsOver() = runBlocking {
        val app = App(three(), Hub.Unknown)
        app.again(false)
        assertEquals(listOf("Not on Yo", "Not on Yo", "Not on Yo"), app.said)
        assertEquals(0, app.disk.kept().count(TO))
    }

    /** One that failed while another waited out its try keeps the bar asking. */
    @Test fun aFailureIsNotTakenBackByAnothersWait() {
        val unsent = three().kept()
        unsent.begin(TO, tapped = false)
        unsent.add(TO, "late")
        unsent.stays(TO, offline = true, tapped = false)
        assertTrue(unsent.waits(TO))
    }

    /** Signed out, or the friend removed, in the middle of a try: nothing of it comes back. */
    @Test fun signedOutMeanwhileNothingIsKept() = runBlocking {
        for (end in listOf<(UnsentYos) -> Unit>({ it.clear() }, { it.drop(TO) })) for (hub in Hub.entries) {
            val app = App(three(), hub)
            app.unsent.sendAgain(TO, true) {
                app.unsent.begin(TO, true)
                end(app.unsent)
                if (hub == Hub.Takes) app.unsent.done(TO) else app.unsent.stays(TO, hub == Hub.Away, true)
            }
            assertEquals(0, app.unsent.count(TO))
            assertTrue(app.unsent.offline().isEmpty() && !app.unsent.waits(TO))
        }
    }

    /** What is not on disk is gone with the process: it never says that it waits. */
    @Test fun whatCouldNotBeSavedAsks() {
        val disk = Disk()
        val unsent = disk.kept()
        disk.full = true
        for (phone in listOf(false, true)) assertFalse(unsent.add(TO, null, offline = true, phone))
        assertTrue(unsent.full && unsent.waits(TO) && unsent.offline().isEmpty())
        disk.full = false
        assertEquals("gone with the process", 0, disk.kept().count(TO))
        // Room again, and tapped without a network: now it waits, over a restart too.
        assertTrue(unsent.stays(TO, offline = true, tapped = true))
        assertTrue(!unsent.full && !unsent.phoneInTheWay())
        assertEquals(2, disk.kept().count(TO))
        assertEquals(listOf(TO), disk.kept().offline())
        // One the disk has goes on waiting though nothing can be written now; one more does not.
        disk.full = true
        assertTrue(unsent.stays(TO, offline = true, tapped = false))
        assertFalse(unsent.add(TO, null, offline = true))
    }

    /** For this phone itself (its clock, its storage) a Yo waits a day, one to a group three, over restarts; then it asks. */
    @Test fun thePhoneIsWaitedForSoLong() = runBlocking {
        val day = 24 * 3_600_000L
        for ((to, most) in listOf(TO to day, "group:$TO" to 3 * day)) {
            val disk = Disk()
            val start = disk.time
            assertTrue(disk.kept().add(to, null, offline = true, phone = true))
            disk.time = start + most - 1
            assertTrue("$to waits", disk.kept().stays(to, offline = true, tapped = false, phone = true))
            disk.time = start + most
            val unsent = disk.kept()
            assertFalse("$to asks", unsent.stays(to, offline = true, tapped = false, phone = true))
            assertTrue(unsent.waits(to) && !unsent.phoneInTheWay() && disk.kept().waits(to))
            // A tap begins it anew.
            assertTrue(unsent.stays(to, offline = true, tapped = true, phone = true))
            disk.time += most - 1
            assertTrue(unsent.stays(to, offline = true, tapped = false, phone = true))
        }
    }

    /** The clock set right goes by years: that is no time waited, and what waits for a network has no end here. */
    @Test fun aCorrectedClockIsNoWait() {
        val disk = Disk()
        val unsent = disk.kept()
        unsent.add(TO, null, offline = true, phone = true)
        disk.time -= 1_000_000L
        assertTrue("set back", unsent.stays(TO, offline = true, tapped = false, phone = true))
        disk.time += 400 * 24 * 3_600_000L
        assertTrue("right now, no network", unsent.stays(TO, offline = true, tapped = false))
        assertTrue("wrong once more: from now on", unsent.stays(TO, offline = true, tapped = false, phone = true))
    }

    /** A widget's tap says how its own friend's Yo stands, not another's. */
    @Test fun aTapKnowsItsFriend() {
        val disk = Disk()
        disk.kept().add("anna", "one", offline = true)
        disk.kept().add("ben", "two")
        val unsent = disk.kept()
        assertEquals(listOf("anna", "ben", null), listOf("one", "two", "three").map(unsent::of))
        assertTrue("anna" in unsent.offline() && "ben" !in unsent.offline())
    }

    @Test fun whatTheBuildBeforeKeptIsRead() = runBlocking {
        val disk = Disk().also { it.write("unsent-yos", """{"$TO":2,"/taps":["old"],"/offline":["$TO"]}""".toByteArray()) }
        assertEquals("", disk.kept().of("old"))
        App(disk, Hub.Takes).again(false)
        assertEquals(2, disk.sent.size)
    }

    private companion object { const val TO = "friend" }

    /** No room to keep it: its bar asks, as it would be gone with Yo. Room again while Yo is open: it goes by itself. One
     *  that failed for another reason still asks. */
    @Test fun whatOnlyLackedRoomGoesOnceThereIs() {
        val disk = Disk(); val unsent = disk.kept()
        disk.full = true
        assertFalse(unsent.add(TO, null, offline = true, phone = true))
        assertFalse(unsent.add(TO, null, offline = true, phone = true))
        assertFalse(unsent.add("other", null, offline = false))
        unsent.roomAgain()
        assertTrue("still full", unsent.offline().isEmpty() && unsent.waits(TO))
        disk.full = false
        unsent.roomAgain()
        assertEquals(listOf(TO), unsent.offline())
        assertEquals("both, none twice", 2, unsent.count(TO))
        assertTrue(unsent.waits("other"))
        assertEquals("on disk", listOf(TO), disk.kept().offline())
    }

    /** The phone is full, and Yo ends: what was tapped then is on disk, by the room held for it, as long as there is some. */
    @Test fun aYoOfAFullPhoneOutlastsTheProcess() {
        val file = java.io.File.createTempFile("reserve", null)
        try {
            val reserve = Reserve(file).also { it.fill() }
            assertEquals(Reserve.SIZE, file.length())
            val disk = object : Secrets by Disk() {
                val files = mutableMapOf<String, ByteArray>()
                var room = 0L
                override fun read(name: String) = files[name]
                /** Only what the reserve gave since the last one is free. */
                override fun write(name: String, value: ByteArray) {
                    if (room - file.length() < value.size) throw java.io.IOException("ENOSPC")
                    room = file.length(); files[name] = value
                }
            }
            disk.room = file.length()
            val unsent = UnsentYos(disk, reserve, { 1_000L }) {}
            repeat(16) { assertTrue("waits: $it", unsent.add(TO, "n$it", null, offline = true, phone = true)) }
            val after = UnsentYos(disk, reserve, { 1_000L }) {}.also { it.load() }
            assertEquals("each once, in turn", List(16) { "n$it" }, after.numbers()[TO])
            assertFalse("used up: never said to wait", unsent.add(TO, "last", null, offline = true, phone = true))
            assertTrue(unsent.waits(TO))
            unsent.keepRoom()
            assertEquals("held again", Reserve.SIZE, file.length())
        } finally { file.delete() }
    }
}
