package app.justyo.android

import java.net.ServerSocket
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import okhttp3.OkHttpClient
import okhttp3.Request
import org.junit.Assert.*
import org.junit.Test

/** "Offline" for the hub: a request from before the return or a network change says nothing, and after a failure the
 *  inbox looks without waiting. */
class ReachabilityTest {
    @Volatile private var now = 100L
    private val shown = java.util.concurrent.CopyOnWriteArrayList<Boolean>()
    private val hub = Reachability(CoroutineScope(Dispatchers.Default), after = 50, clock = { now }) { shown += it }
    private fun settled() = Thread.sleep(300)

    @Test fun theOldLongPollFailingAfterTheReturnIsNotOffline() {
        hub.foreground()                      // back in front at 100
        hub.reached(true, 110)                // a request of the return, on a fresh connection
        hub.reached(false, 20)                // the long poll from before the background, on its dead connection
        settled()
        assertFalse(hub.offline)
        assertEquals(25uL, hub.inboxWait(false))
    }

    @Test fun norOneCutOffByAnotherNetwork() {
        hub.network(true)                     // Wi-Fi to cellular at 100
        hub.reached(false, 90)
        settled()
        assertFalse(hub.offline)
    }

    @Test fun norOneOlderThanAnAnswer() {
        hub.reached(true, 60)
        hub.reached(false, 50)
        settled()
        assertFalse(hub.offline)
    }

    @Test fun aNewFailureIsAndTheInboxLooksAtOnce() {
        hub.foreground()
        hub.reached(false, 110)
        assertEquals(0uL, hub.inboxWait(false))
        settled()
        assertTrue(hub.offline)
        hub.reached(true, 120)
        assertFalse(hub.offline)
        assertEquals(listOf(true, false), shown.toList())
        assertEquals(0uL, hub.inboxWait(true))
        assertEquals(25uL, hub.inboxWait(false))
    }

    /** The timer's end and the return at once: ended while it waited for the lock, the old timer says nothing, and a new
     *  failure has its whole time. */
    @Test fun aTimerEndedAsItRanOutSaysNothing() {
        val slow = Reachability(CoroutineScope(Dispatchers.Default), after = 400, clock = { now }) { shown += it }
        slow.reached(false, 110)
        synchronized(slow) {
            Thread.sleep(700)                 // run out, and waiting for the lock
            now = 200
            slow.foreground()
            slow.reached(false, 210)
        }
        Thread.sleep(150)
        assertFalse("not before its time", slow.offline)
        Thread.sleep(600)
        assertTrue(slow.offline)
    }

    @Test fun noNetworkStaysOfflineBackInFront() {
        hub.network(false)
        settled()
        assertTrue(hub.offline)
        hub.foreground()
        settled()
        assertTrue(hub.offline)
        hub.network(true)
        assertFalse(hub.offline)
    }

    /** Android did not tell of the network that came back: the hub's answer does. */
    @Test fun anAnswerEndsALostNetworkAndroidDoesNotTakeBack() {
        hub.network(false)                    // lost at 100
        settled()
        assertTrue(hub.offline)
        hub.reached(true, 90)                 // begun before: says nothing of now
        assertTrue(hub.offline)
        hub.reached(true, 110)
        assertFalse(hub.offline)
        assertFalse("the inbox waits as with a network", hub.local)
        hub.foreground()
        settled()
        assertFalse("nor is it back a moment later", hub.offline)
        now = 200
        hub.network(false)                    // lost again
        hub.reached(true, 150)
        settled()
        assertTrue(hub.offline)
        hub.there(210)                        // refused for the phone's clock alone
        assertFalse(hub.offline)
    }

    /** Why the old long poll comes back late: dropping the connections (`forgetConnections`) leaves one in use alone. */
    @Test fun droppedConnectionsKeepTheOneInUse() {
        ServerSocket(0).use { server ->
            thread(isDaemon = true) { runCatching { while (true) server.accept() } }
            val client = OkHttpClient.Builder().readTimeout(2, TimeUnit.SECONDS).build()
            val call = client.newCall(Request.Builder().url("http://127.0.0.1:${server.localPort}/").build())
            val began = System.nanoTime()
            var took = 0L
            val poll = thread { runCatching { call.execute() }; took = System.nanoTime() - began }
            Thread.sleep(500)
            client.connectionPool.evictAll()
            poll.join(10_000)
            assertTrue("ended only at its timeout", took > 1_800_000_000L)
        }
    }
}
