package app.justyo.android

import app.justyo.android.PushRegistration.Renewal
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** The push token at the hub (`PushRegistration`): whatever runs at once, the hub ends with the last valid one. */
class PushRegistrationTest {
    /** The push service and the hub: a renewal deletes the token there is and makes the next. */
    private class World {
        @Volatile var made = 1
        @Volatile var token: String? = "t1"
        @Volatile var hub: String? = "t1"
        @Volatile var renewals = 0
        @Volatile var unsure = 0
        @Volatile var refuses: Exception? = null
        /** Holds the first registration of a token until it is completed. */
        val held = mutableMapOf<String, CompletableDeferred<Unit>>()
        val asked = mutableMapOf<String, CompletableDeferred<Unit>>()

        fun hold(token: String) { held[token] = CompletableDeferred(); asked[token] = CompletableDeferred() }
        fun next() = "t${++made}".also { token = it }

        val push = PushRegistration(
            token = { renew -> if (renew) { renewals++; next() } else token },
            register = { token, _ ->
                asked[token]?.complete(Unit); held[token]?.await()
                refuses?.let { throw it }
                hub = token; true
            },
            none = { hub = null }, unsure = { unsure++ })
    }

    @Test fun aSecondRenewalWhileOneRunsDoesNothing() = runBlocking(Dispatchers.Default) {
        val w = World(); w.hold("t2")
        assertTrue(w.push.begin())
        val first = launch { w.push.renew() }
        w.asked.getValue("t2").await()
        assertEquals("said by the repository, so a page opened anew shows it", Renewal.Running, w.push.renewal.value)
        val again = w.push.begin()
        val second = if (again) launch { w.push.renew() } else null
        delay(100)
        w.held.getValue("t2").complete(Unit)
        first.join(); second?.join()
        assertFalse("the page left and opened again, the banner's retry", again)
        assertEquals(1, w.renewals)
        assertEquals("not the deleted token", w.token, w.hub)
        assertEquals(Renewal.Done, w.push.renewal.value)
    }

    @Test fun aRegistrationWithTheTokenOfBeforeDoesNotUndoTheRenewal() = runBlocking(Dispatchers.Default) {
        val w = World(); w.hold("t1")
        val work = launch { w.push.send() }
        w.asked.getValue("t1").await() // it has read t1 and is on its way to the hub
        w.push.begin()
        val renewal = launch { w.push.renew() }
        delay(100)
        w.held.getValue("t1").complete(Unit)
        work.join(); renewal.join()
        assertEquals("t2", w.token)
        assertEquals("t2", w.hub)
    }

    @Test fun aNewTokenFromTheSystemDuringTheRenewalStays() = runBlocking(Dispatchers.Default) {
        val w = World(); w.hold("t2")
        w.push.begin()
        val renewal = launch { w.push.renew() }
        w.asked.getValue("t2").await()
        w.next() // onNewToken, which starts the work
        val work = launch { w.push.send() }
        delay(100)
        w.held.getValue("t2").complete(Unit)
        renewal.join(); work.join()
        assertEquals("t3", w.hub)
    }

    @Test fun manyAtOnceEndWithTheLastToken() = runBlocking(Dispatchers.Default) {
        repeat(200) {
            val w = World()
            List(8) { n -> async { if (n % 2 == 0) { if (w.push.begin()) w.push.renew() } else w.push.send() } }.forEach { it.await() }
            assertEquals(w.token, w.hub)
        }
    }

    @Test fun aRenewalThatFailedSaysSoAndMayRunAgain() = runBlocking {
        val w = World(); val offline = java.io.IOException("offline")
        w.refuses = offline
        w.push.begin()
        assertThrows(java.io.IOException::class.java) { runBlocking { w.push.renew() } }
        assertEquals(Renewal.Failed(offline), w.push.renewal.value)
        assertEquals("the token of before may be deleted: registered again by the work, not Ready until then", 1, w.unsure)
        w.refuses = null
        w.push.send()
        assertEquals("the hub has it now", Renewal.Idle, w.push.renewal.value)
        assertEquals(w.token, w.hub)
        assertTrue(w.push.begin())
        w.push.renew()
        assertEquals(Renewal.Done, w.push.renewal.value)
        w.push.seen()
        assertEquals(Renewal.Idle, w.push.renewal.value)
    }

    /** Signed out while Google makes the token, the next account in: nothing of the first is registered, said or thrown, and
     *  the second's own renewal runs. */
    @Test fun aRenewalOfTheAccountBeforeLeavesNothing() = runBlocking {
        for (fails in listOf(false, true)) {
            val sessions = Sessions<String>()
            val hub = ArrayList<String>()
            var unsure = 0; var made = 0
            lateinit var push: PushRegistration
            push = PushRegistration({ _ ->
                if (++made == 1) {
                    sessions.end(); push.signedOut(); sessions.begin("B")
                    assertTrue("not kept from its own", push.begin(2))
                    if (fails) throw java.io.IOException("offline")
                }
                "t$made"
            }, { token, _ -> hub += token; true }, {}, { unsure++ }, sessions::isOver)
            sessions.begin("A")
            assertTrue(push.begin(1))
            push.renew(1)
            assertEquals(emptyList<String>(), hub)
            assertEquals(0, unsure)
            assertEquals("the second's", Renewal.Running, push.renewal.value)
            push.renew(1)
            assertEquals("no token of the second's is deleted", 1, made)
            push.renew(2)
            assertEquals(listOf("t2"), hub)
            assertEquals(Renewal.Done, push.renewal.value)
        }
    }

    @Test fun noTokenIsNotDone() = runBlocking {
        val push = PushRegistration({ null }, { _, _ -> true }, {}, {})
        push.begin(); push.renew()
        assertEquals(Renewal.Failed(null), push.renewal.value)
    }
}
