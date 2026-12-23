package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

/** One widget tap is one Yo. Android stops the tap's work as another app opens and runs it once more later, though its Yo
 *  went (a Samsung, 22.12.); or Yo ends in it. The steps are the app's (`Repository.sendWidgetYo`, `sendNow`), its core a
 *  stand-in that keeps a number with the Yo in one write, as the core does (`a_widgets_yo_goes_once_wherever_yo_ends`). */
class WidgetOnceTest {
    /** Yo ended: nothing after it runs, no `finally` of the app's counts. */
    private class Ended : Error()
    private enum class Cut { Stopped, Ended }

    /** What is on the phone's disk. */
    private class Disk : Secrets {
        val files = mutableMapOf<String, ByteArray>()
        override fun read(name: String) = files[name]
        override fun write(name: String, value: ByteArray) { files[name] = value }
        override fun delete(name: String) { files.remove(name) }
        override fun names() = files.keys.toList()
        /** The core's outbox: a number for each Yo in it, or that was. */
        val sent = mutableListOf<String>()
    }

    /** The [at]-th step is the last of this run; [steps]: how many there were. */
    private class Run(val at: Int, val cut: Cut, val job: Job) {
        var steps = 0
        fun step() {
            if (steps++ != at) return
            if (cut == Cut.Ended) throw Ended()
            job.cancel()
        }
    }

    /** A work's run. [offline]: nothing goes, nor is it queued. [late]: `YoWork.mayHaveGone`. */
    private suspend fun work(disk: Disk, tap: String, run: Run?, offline: Boolean, numbered: Boolean, late: Boolean = false) = withContext(Dispatchers.IO) {
        val unsent = UnsentYos(disk).also { it.load() }
        run?.step()
        if (numbered && unsent.of(tap) != null) return@withContext
        if (late) { unsent.addUnlessGone("friend", tap) { it in disk.sent }; return@withContext }
        currentCoroutineContext().let { if (it[Job]?.isCancelled == true) throw CancellationException() } // the lock's
        sendOnce(send = {
            run?.step()
            if (numbered && tap in disk.sent) null
            else {
                if (offline) { run?.step(); throw IOException("offline") }
                disk.sent += tap
                run?.step() // on its way
                run?.step() // the hub has it, its answer comes
                "sent"
            }
        }, failed = { run?.step(); unsent.add("friend", if (numbered) tap else null); run?.step() },
            went = { if (it != null) { run?.step(); disk.write("list", ByteArray(1)); run?.step() } },
            after = { throw it }, anew = numbered)
        run?.step()
    }

    /** The tap's work cut at its [at]-th step, and run again as often as Android does. False: it ended before. */
    private fun cut(disk: Disk, at: Int, cut: Cut, offline: Boolean, numbered: Boolean, late: Boolean): Boolean {
        var steps = 0
        val done = runBlocking {
            val job = Job()
            val run = Run(at, cut, job)
            try { withContext(job) { work(disk, "tap", run, offline, numbered) }; true }
            catch (_: CancellationException) { false } catch (_: Ended) { false }
            finally { steps = run.steps; job.cancel() }
        }
        if (steps <= at) { assertTrue(done); return false }
        // A work stopped is not done to Android, however far it came.
        repeat(2) { runBlocking { work(disk, "tap", null, offline = false, numbered, late) } }
        return true
    }

    /** The Yos of one tap: those that went, and those a tap on the bar would send. */
    private fun yos(at: Int, cut: Cut, offline: Boolean, numbered: Boolean = true, late: Boolean = false): Int? {
        val disk = Disk()
        if (!cut(disk, at, cut, offline, numbered, late)) return null
        val unsent = UnsentYos(disk).also { it.load() }
        return disk.sent.size + unsent.count("friend")
    }

    @Test fun aTapIsOneYoWhereverItsWorkIsCut() {
        for (late in listOf(false, true)) for (cut in Cut.entries) for (offline in listOf(false, true)) {
            var at = 0
            while (true) {
                val yos = yos(at, cut, offline, late = late) ?: break
                assertEquals("$cut at $at, offline $offline, late $late", 1, yos)
                at++
            }
            assertTrue("steps on the way: $at", at >= 5)
        }
    }

    /** As it was: stopped as the hub had it (seen on the phone), each run anew, two here, sent one more. */
    @Test fun withoutItsNumberEachRunSent() {
        assertTrue((0..4).any { yos(it, Cut.Stopped, offline = false, numbered = false) == 3 })
        assertTrue((0..4).any { yos(it, Cut.Ended, offline = false, numbered = false) == 3 })
    }

    /** Run anew over an hour later, or the clock set back: a Yo that went is not said to be "Not Sent", or the tap on it sent
     *  a second one. One the core knows nothing of waits for that tap, once. */
    @Test fun lateItAsksOnlyWhereItDidNotGo() = runBlocking {
        val disk = Disk()
        work(disk, "went", null, offline = false, numbered = true)
        repeat(2) { work(disk, "went", null, offline = false, numbered = true, late = true) }
        assertFalse(UnsentYos(disk).also { it.load() }.waits("friend"))
        repeat(2) { work(disk, "not", null, offline = false, numbered = true, late = true) }
        assertEquals(listOf("went"), disk.sent)
        assertEquals(1, UnsentYos(disk).also { it.load() }.count("friend"))
    }

    @Test fun twoTapsAreTwo() = runBlocking {
        val disk = Disk()
        for (tap in listOf("one", "two", "one")) work(disk, tap, null, offline = false, numbered = true)
        assertEquals(listOf("one", "two"), disk.sent)
    }

    /** What the build before kept is read, and its targets are no taps. */
    @Test fun whatWasKeptBeforeIsRead() {
        val disk = Disk().also { it.write("unsent-yos", """{"group:ab":2,"friend":1}""".toByteArray()) }
        val unsent = UnsentYos(disk).also { it.load() }
        assertEquals(setOf("group:ab", "friend"), unsent.targets().toSet())
        unsent.add("friend", "tap")
        val again = UnsentYos(disk).also { it.load() }
        assertEquals(setOf("group:ab", "friend"), again.targets().toSet())
        assertTrue(again.of("tap") == "friend" && again.of("friend") == null)
        assertEquals(2, again.count("friend"))
        again.drop("friend")
        assertFalse(UnsentYos(disk).also { it.load() }.waits("friend"))
    }

    /** Without a network a Yo goes by itself, also after a restart; one that failed beside it makes the bar ask. */
    @Test fun oneWithoutANetworkIsNeverForATap() {
        val disk = Disk()
        fun kept() = UnsentYos(disk).also { it.load() }
        kept().add("friend", null, offline = true)
        assertFalse(kept().waits("friend"))
        assertEquals(listOf("friend"), kept().offline())
        // Yo ended in the try: still kept, under its number. The try over: as it ended.
        val number = kept().begin("friend", tapped = false)
        assertEquals(listOf("friend"), kept().offline())
        assertEquals(number, kept().begin("friend", tapped = false))
        kept().done("friend")
        assertEquals(emptyList<String>(), kept().targets())
        kept().add("friend", null, offline = true)
        kept().add("friend", null)
        assertTrue(kept().waits("friend") && kept().offline().isEmpty())
        kept().add("friend", null, offline = true)
        assertTrue("one failed", kept().waits("friend"))
        assertEquals(3, kept().count("friend"))
    }

    /** Within the hour the core knows whether its Yo went; later it may not, and then the bar asks. */
    @Test fun aWorkRunAnewLongAfterIsNotSentBlindly() {
        val at = 1_000_000_000L
        val minute = 60_000L
        assertFalse("never ran", YoWork.mayHaveGone(0, at, at + 600 * minute))
        assertFalse(YoWork.mayHaveGone(1, at, at + 50 * minute))
        assertTrue(YoWork.mayHaveGone(1, at, at + 60 * minute))
        assertTrue("the clock was set back", YoWork.mayHaveGone(1, at, at - 1))
        assertTrue("from the build before", YoWork.mayHaveGone(1, 0, at))
    }
}
