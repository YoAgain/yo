package app.justyo.android

import android.content.ContextWrapper
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import uniffi.yo.*
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch

/** The queue itself with a core of the test's own: photos whose friend's key changed, and an account changed meanwhile. */
class MediaQueueTest {
    private class Kept : Secrets {
        val all = ConcurrentHashMap<String, ByteArray>()
        override fun read(name: String) = all[name]
        override fun write(name: String, value: ByteArray) { all[name] = value }
        override fun delete(name: String) { all.remove(name) }
        override fun names() = all.keys.toList()
    }

    /** `send` answers for the photo's number (its id's only byte). */
    private class Core(private val user: String, val answer: (Int) -> Unit) : YoClient(NoHandle) {
        val asked = CopyOnWriteArrayList<Int>()
        override fun userId() = user
        override fun send(target: SendTarget, kind: MessageKind): List<YoEvent> {
            val photo = (kind as MessageKind.Photo).media.id.first().toInt()
            asked += photo
            answer(photo)
            return emptyList()
        }
        override fun close() = Unit
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val sessions = Sessions<YoClient>()
    private val kept = Kept()
    private val said = CopyOnWriteArrayList<String>()
    private val queue = MediaQueue(ContextWrapper(null), kept, scope, { sessions.now }, { _, _ -> }, { }).also { queue ->
        queue.waiting = { _, what -> said += what.name }
        queue.sent = { _, _, _ -> said += "sent" }
        queue.unsent = { _, on -> said += "unsent $on" }
    }

    /** Photos uploaded, about to be sent: the manifest as a launch finds it. */
    private fun line(owner: String, vararg photos: Int) = kept.write("outbox", JSONArray(photos.map { photo ->
        val media = YoMedia(byteArrayOf(photo.toByte()), ByteArray(1), ByteArray(1), 1u, 8u, 8u)
        JSONObject().put("id", "$photo").put("owner", owner).put("target", "friend").put("media", MediaQueue.mediaJson(media))
            .put("video", false).put("duration", 0).put("held", false).put("uploaded", true)
    }).toString().toByteArray())

    private suspend fun until(what: String, done: suspend () -> Boolean) = try {
        withTimeout(10_000) { while (!done()) delay(10) }
    } catch (e: kotlinx.coroutines.TimeoutCancellationException) { throw AssertionError("$what: $said", e) }

    @Before fun clean() = Problems.clear()
    @After fun end() { scope.cancel(); Problems.clear() }

    /** The first is in the core's outbox (`Held`), the second never was (`Unconfirmed`): it waits here, said as that and
     *  not as a failure, and goes with the confirmation, without a tap. Each once. */
    @Test fun twoPhotosToANewKeyGoOnceItIsConfirmed() = runBlocking {
        var confirmed = false
        val core = Core("A") { photo ->
            if (!confirmed) throw if (photo == 1) YoException.Held() else YoException.Unconfirmed()
        }
        sessions.begin(core)
        line("A", 1, 2)
        queue.wake()
        until("both told") { said.size == 2 }
        assertEquals(listOf("CONFIRM_NEW_KEY", "CONFIRM_NEW_KEY"), said)
        assertEquals("in the core's outbox: not sent, no toast", false, queue.went("1"))
        assertEquals("in line here: the same", false, queue.went("2"))
        assertNull("nothing failed", Problems.text.value)
        assertTrue("still in line", queue.isWaiting("2"))

        // Looked at again meanwhile (a Yo came, Yo opened): neither told again nor asked of the core.
        queue.wake(); delay(200)
        assertEquals(listOf(1, 2), core.asked)

        confirmed = true
        queue.retry("friend") // `Repository.confirm`
        until("the second went") { said.last() == "sent" }
        assertEquals(true, queue.went("2"))
        assertEquals("the first is the outbox's, never sent again", listOf(1, 2, 2), core.asked)
        assertEquals(listOf("CONFIRM_NEW_KEY", "CONFIRM_NEW_KEY", "sent"), said)
    }

    /** Confirmed on another device: found at a wake after a while. */
    @Test fun aKeyConfirmedElsewhereIsFound() = runBlocking {
        var confirmed = false
        sessions.begin(Core("A") { if (!confirmed) throw YoException.Unconfirmed() })
        line("A", 1)
        queue.wake()
        until("waits") { said.size == 1 }
        confirmed = true
        android.os.SystemClock.now += Backoff.CONFIRM_MS + 1
        queue.wake()
        until("went") { queue.went("1") == true }
    }

    /** The first account's photo ends after it is signed out and the next one in: nothing of it is told to that one. */
    @Test fun anAccountChangedDuringASendIsToldNothingOfIt() = runBlocking {
        for (end in listOf(YoException.Closed(), YoException.Network("gone"), YoException.Unconfirmed())) {
            val (sending, over) = CountDownLatch(1) to CountDownLatch(1)
            sessions.begin(Core("A") { sending.countDown(); over.await(); throw end })
            line("A", 1)
            queue.wake()
            sending.await()
            // As `Repository.signOut`: the session first, the queue once its turn comes.
            sessions.end()
            sessions.begin(Core("B") { })
            over.countDown()
            delay(300)
            assertNull("$end before the queue is cleared", Problems.text.value)
            queue.clear(); kept.all.clear()
            delay(100)
            assertNull("$end after", Problems.text.value)
            assertEquals("$end", emptyList<String>(), said)
        }
    }

    @Test fun whatWaitsIsNoFailure() {
        assertEquals(true, waitOf(YoException.Held())?.queued)
        assertEquals(true, waitOf(YoException.Outdated())?.queued)
        assertEquals("never queued", false, waitOf(YoException.Unconfirmed())?.queued)
        for (failed in listOf(YoException.Blocked(), YoException.Replaced(), YoException.Network("gone"), java.io.IOException())) {
            assertNull("$failed", waitOf(failed))
        }
    }
}
