package app.justyo.android

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import uniffi.oy.Header
import uniffi.oy.HttpResult
import uniffi.oy.HttpTransport
import uniffi.yo.*

/** The name field's spinner and the button's on a connection that says nothing: a tenth of the app's times. The core's own
 *  name field runs on it, as on the welcome screen. */
class SignUpLineTest {
    private enum class Way { FREE, SILENT, SLOW, BROKEN }
    /** What the connections there were do, and the new ones. */
    @Volatile private var kept = Way.SILENT
    @Volatile private var new = Way.FREE
    private val renewed = AtomicInteger()
    private val asked = CopyOnWriteArrayList<String>()
    private val bodies = CopyOnWriteArrayList<ByteArray>()
    private val told = CopyOnWriteArrayList<String>()
    private val never = CountDownLatch(1)
    @After fun end() = never.countDown()

    private val hub = object : HttpTransport {
        override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult {
            asked += "$method $path"; bodies += body
            // Whether the registration before came through after all: it did not.
            if (path == "/v1/lookup") return HttpResult(404u, byteArrayOf(), null, emptyList())
            when (if (renewed.get() == 0) kept else new) {
                Way.FREE -> Unit
                Way.SILENT -> never.await(7, TimeUnit.SECONDS).also { return none() }
                Way.SLOW -> Thread.sleep(500)
                Way.BROKEN -> return none()
            }
            return HttpResult(204u, byteArrayOf(), null, listOf(Header("yo-name-min", "4")))
        }
        override fun opened(method: String, path: String, status: UShort) {}
    }
    private fun none() = HttpResult(0u, byteArrayOf(), "no answer", emptyList())
    private fun line(step: String = "name check") = SignUpLine(hub, step, 800, 1_500, 80_000, renew = { renewed.incrementAndGet() }, gaveUp = { told += it })

    /** The welcome screen: a name typed, Sign Up tapped or not, until no spinner stands. */
    private class Shown(val state: YoNameState, val ms: Long)
    private fun welcome(line: SignUpLine, name: String, tapped: Boolean, field: YoNameField = field(line)): Shown {
        val began = System.nanoTime()
        line.start()
        var check = field.typed(name, false)!!
        if (tapped) assertEquals(YoSignUp.WAIT, field.signUp())
        while (true) {
            val state = field.check(check)
            if (state.phase == YoNamePhase.OFFLINE && state.decided == null && line.again()) { check = field.checkAnew(name, false)!!; continue }
            return Shown(state, (System.nanoTime() - began) / 1_000_000)
        }
    }
    private fun field(line: SignUpLine) = YoNameField(line).apply { deviceDone(0u, null) }

    @Test fun aDeadConnectionIsLeftAndTheNameCheckedOnANewOne() {
        for (tapped in listOf(false, true)) {
            renewed.set(0)
            val shown = welcome(line(), "Karu", tapped)
            assertEquals(YoNamePhase.OK, shown.state.phase)
            assertEquals(if (tapped) YoSignUp.GO else null, shown.state.decided)
            assertTrue("${shown.ms} ms", shown.ms < 1_500)
            assertEquals(1, renewed.get())
        }
        assertTrue("nothing to report", told.isEmpty())
    }

    @Test fun nothingAnswersAndNoSpinnerStaysLongerThanItsTime() {
        new = Way.SILENT
        for (tapped in listOf(false, true)) {
            renewed.set(0); told.clear()
            val line = line()
            val shown = welcome(line, "Karu", tapped)
            assertEquals(YoNamePhase.OFFLINE, shown.state.phase)
            assertFalse(shown.state.signupPending)
            assertTrue("${shown.ms} ms", shown.ms in 1_300..2_200)
            assertEquals("told once", 1, told.size)
            assertTrue(told[0], told[0].startsWith("name check: no answer in ") && "kept connection 0.8 s" in told[0] && "new connection" in told[0])
            assertFalse("never the name", "karu" in told[0].lowercase())
            new = Way.FREE
            assertEquals("tapped again", YoNamePhase.OK, welcome(line, "Karu", tapped).state.phase)
            new = Way.SILENT
        }
    }

    /** The case: one name after the other on the dead connection, each spinning for its whole time. */
    @Test fun anotherNameIsNotHeldUpByTheOneBefore() {
        val line = line(); val field = field(line)
        line.start()
        val first = field.typed("Karu", false)!!
        val before = thread { field.check(first) }
        Thread.sleep(600)
        val shown = welcome(line, "Karuna", false, field)
        assertEquals(YoNamePhase.OK, shown.state.phase)
        assertTrue("the silence before counts: ${shown.ms} ms", shown.ms < 900)
        before.join(2_000); assertFalse(before.isAlive)
        assertEquals(YoNamePhase.OK, field.state().phase)
    }

    /** The device check found it silent since the welcome came. */
    @Test fun aConnectionLongSilentIsLeftAtOnce() {
        val line = line(); val field = YoNameField(line)
        thread(isDaemon = true) { field.startDeviceCheck() }
        Thread.sleep(900); field.deviceDone(0u, null)
        val shown = welcome(line, "Karu", true, field)
        assertEquals(YoSignUp.GO, shown.state.decided)
        assertTrue("${shown.ms} ms", shown.ms < 500)
    }

    @Test fun aSlowHubIsWaitedFor() {
        kept = Way.SLOW
        val shown = welcome(line(), "Karu", true)
        assertEquals(YoSignUp.GO, shown.state.decided)
        assertEquals("on the connection there is", 0, renewed.get())
        assertEquals(1, asked.size)
    }

    @Test fun aConnectionThatBreaksIsNotWaitedFor() {
        kept = Way.BROKEN
        val shown = welcome(line(), "Karu", false)
        assertEquals(YoNamePhase.OK, shown.state.phase)
        assertTrue("${shown.ms} ms", shown.ms < 400)
    }

    private fun register(line: SignUpLine) = line.request("POST", "/v1/register", emptyList(), ByteArray(10))

    @Test fun eachStepOfARegistrationHasItsOwnTimeAndTheClientNone() {
        kept = Way.SLOW
        val line = line("register"); line.start()
        // Longer than the time in all, each answered.
        repeat(4) { assertEquals(204, register(line).status.toInt()) }
        kept = Way.SILENT; new = Way.SILENT
        val lost = register(line)
        assertEquals("lost: the core asks again", 0, lost.status.toInt()); assertFalse(lost.error!!.startsWith("cut:"))
        assertTrue("then it is to stop", register(line).error!!.startsWith("cut:"))
        assertEquals("nothing goes out any more", asked.size, run { register(line); asked.size })
        assertEquals(1, told.size)
        // The inbox's long wait on the client made: not cut short.
        line.done(); new = Way.FREE; renewed.set(0); kept = Way.SLOW
        line.start(); Thread.sleep(1_600)
        assertEquals(204, line.request("GET", "/v1/inbox?wait=25", emptyList(), byteArrayOf()).status.toInt())
    }

    /** The core itself: its tries end with the line's time, and Sign Up tapped again goes on with the registration it saved. */
    @Test(timeout = 60_000) fun aRegistrationWithoutAnAnswerEndsAndGoesOnAsTheSame() {
        new = Way.SILENT
        val dir = java.nio.file.Files.createTempDirectory("yo-sign-up").toFile()
        try {
            val key = ByteArray(32) { 7 }; val secret = ByteArray(32) { 9 }
            val quiet = object : StateDiagnostics { override fun failure(kind: String) = Unit }
            val db = StateDb.openFresh(java.io.File(dir, "state.sqlite").path, key, quiet)
            fun tap(): Long {
                renewed.set(0)
                val line = line("register"); line.start()
                val began = System.nanoTime()
                assertThrows(YoException.Network::class.java) {
                    YoClient.registerUsernameDb(line, db, key, null, "Karu", secret, null, null, null, 0u, "", null)
                }
                return (System.nanoTime() - began) / 1_000_000
            }
            val first = tap(); val before = asked.size
            assertTrue("$first ms", first in 1_300..4_000)
            assertTrue("asked again on the new connection: $asked", asked.size >= 2)
            val second = tap()
            assertTrue("$second ms", second < 4_000)
            val sent = asked.indices.filter { asked[it] == "POST /v1/register" }
            assertTrue("$asked", sent.count { it < before } >= 2 && sent.any { it >= before })
            sent.forEach { assertArrayEquals("the same account and device", bodies[0], bodies[it]) }
            assertEquals(2, told.size)
        } finally { dir.deleteRecursively() }
    }

    @Test fun aLargeBodyHasItsTimeOnASlowLine() {
        val line = line("register"); line.start()
        val began = System.nanoTime()
        line.request("POST", "/v1/register", emptyList(), ByteArray(80_000))
        assertTrue("the first try has no more", (System.nanoTime() - began) / 1_000_000 < 1_200)
        new = Way.SILENT
        line.request("POST", "/v1/register", emptyList(), ByteArray(80_000))
        assertTrue((System.nanoTime() - began) / 1_000_000 in 2_300..3_200)
    }
}
