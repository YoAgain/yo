package app.justyo.android

import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

/** "Offline" tapped: new connections, the inbox's look from before ends at once, nothing that sends is cut off. */
class HubLinesTest {
    private val server = ServerSocket(0)
    private val requests = CopyOnWriteArrayList<kotlin.Pair<String, Socket>>()
    private var now = 0L
    private val others = AtomicInteger()
    private val lines = HubLines({ now }, { others.incrementAndGet() }) { OkHttpClient.Builder().readTimeout(20, TimeUnit.SECONDS).build() }
    init {
        // A hub that takes each request and answers only when told to.
        thread(isDaemon = true) { runCatching { while (true) server.accept().let { socket -> thread(isDaemon = true) { runCatching {
            val input = socket.getInputStream().bufferedReader()
            while (true) {
                val first = input.readLine() ?: break
                while (input.readLine().isNotEmpty()) Unit
                requests += first to socket
            }
        } } } } }
    }
    @After fun end() = server.close()

    private lateinit var asked: Request
    private class Asked { @Volatile var code = 0; lateinit var on: Thread; fun ends(ms: Long): Boolean { on.join(ms); return !on.isAlive } }
    private fun ask(method: String, path: String) = Asked().also { asked ->
        val url = Request.Builder().url("http://127.0.0.1:${server.localPort}$path").method(method, if (method == "GET") null else "".toRequestBody())
        this.asked = HubLines.mark(url, method, path).build()
        val call = lines.signed.newCall(this.asked)
        val before = requests.size
        asked.on = thread { runCatching { call.execute().use { asked.code = it.code } } }
        for (i in 0..200) if (requests.size == before) Thread.sleep(10)
    }
    private fun answer(path: String) = requests.first { path in it.first }.second.getOutputStream().run {
        write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".toByteArray()); flush()
    }

    @Test fun theInboxLookEndsAtOnceAndASendGoesOn() {
        val look = ask("GET", "/v1/inbox?wait=25")
        val send = ask("POST", "/v1/messages")
        val told = AtomicInteger()
        assertTrue(lines.renew { assertTrue("told before the look ends", look.on.isAlive); told.incrementAndGet() })
        assertEquals(1, told.get())
        assertTrue("the look from before ends", look.ends(2_000))
        assertFalse("a send is not cut off", send.ends(300))
        answer("/v1/messages")
        assertTrue(send.ends(2_000))
        assertEquals(200, send.code)
        assertEquals("sent once", 1, requests.count { "/v1/messages" in it.first })
    }

    @Test fun whatStartsAfterItGoesOnANewConnection() {
        ask("GET", "/v1/devices").let { answer("/v1/devices"); it.ends(2_000) }
        ask("GET", "/v1/again").let { answer("/v1/again"); it.ends(2_000) }
        assertSame("kept between requests", requests[0].second, requests[1].second)
        lines.renew()
        ask("GET", "/v1/new").let { answer("/v1/new"); it.ends(2_000) }
        assertNotSame(requests[0].second, requests[2].second)
    }

    @Test fun aLostNetworkEndsWhatIsUnderWayAndItsConnections() {
        ask("GET", "/v1/devices").let { answer("/v1/devices"); it.ends(2_000) }
        val send = ask("POST", "/v1/messages")
        lines.lost()
        assertTrue("nothing waits for an answer that cannot come", send.ends(2_000))
        assertEquals(0, send.code)
        ask("GET", "/v1/new").let { answer("/v1/new"); it.ends(2_000) }
        assertNotSame("never on a connection of the lost network", requests[0].second, requests.last().second)
        assertFalse("no tap", lines.renewedWithin(60_000))
    }

    @Test fun aLostNetworkEndsAlsoWhatWentOnFromBefore() {
        val send = ask("POST", "/v1/messages")
        lines.changed { }; lines.changed { }
        assertFalse(send.ends(300))
        lines.lost()
        assertTrue(send.ends(2_000))
    }

    @Test fun anotherNetworkEndsTheLookAndLeavesASend() {
        ask("GET", "/v1/devices").let { answer("/v1/devices"); it.ends(2_000) }
        val look = ask("GET", "/v1/inbox?wait=25")
        val send = ask("POST", "/v1/messages")
        repeat(2) { lines.changed { } }
        assertEquals("Cronet's too, each time", 2, others.get())
        assertTrue(look.ends(2_000))
        assertFalse("a send is not cut off", send.ends(300))
        answer("/v1/messages"); assertTrue(send.ends(2_000)); assertEquals(200, send.code)
        ask("GET", "/v1/new").let { answer("/v1/new"); it.ends(2_000) }
        assertTrue("a new connection", requests.dropLast(1).none { it.second === requests.last().second })
        assertFalse("no tap", lines.renewedWithin(60_000))
    }

    @Test fun aLookEndedHereIsNotTheNetworksFault() {
        val cut = ask("GET", "/v1/inbox?wait=25"); val first = asked.tag(HubLines.Look::class.java)!!
        lines.changed { }; assertTrue(cut.ends(2_000)); assertTrue(first.cut)
        val lost = ask("GET", "/v1/inbox?wait=0"); val second = asked.tag(HubLines.Look::class.java)!!
        lines.lost(); assertTrue(lost.ends(2_000)); assertFalse("no network is", second.cut)
    }

    @Test fun manyTapsAreOne() {
        val told = AtomicInteger()
        val taps = (1..20).count { lines.renew { told.incrementAndGet() } }
        assertEquals(1, taps); assertEquals(1, told.get())
        val look = ask("GET", "/v1/inbox?wait=0")
        now += TimeUnit.MILLISECONDS.toNanos(HubLines.AGAIN_MS - 1)
        assertFalse(lines.renew()); assertFalse("the look it began goes on", look.ends(300))
        now += TimeUnit.MILLISECONDS.toNanos(1)
        assertTrue(lines.renew()); assertTrue(look.ends(2_000))
    }

    @Test fun onlyTheInboxLooks() {
        assertTrue(HubLines.looks("GET", "/v1/inbox?wait=25&split=1"))
        assertFalse(HubLines.looks("POST", "/v1/inbox"))
        assertFalse(HubLines.looks("GET", "/v1/inboxes"))
        assertFalse(HubLines.looks("GET", "/v1/blobs/a"))
    }
}
