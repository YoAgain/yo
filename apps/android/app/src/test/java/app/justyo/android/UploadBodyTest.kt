package app.justyo.android

import java.io.IOException
import java.lang.ref.WeakReference
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import okio.Buffer
import okio.Sink
import okio.Timeout
import okio.buffer
import org.junit.Assert.*
import org.junit.Test

class UploadBodyTest {
    /** As Cronet's bridge: each write waits until the network asks for more, and after a cut it never does. */
    private class Silent : Sink {
        val waits = CountDownLatch(1)
        override fun write(source: Buffer, byteCount: Long) {
            waits.countDown()
            try { CountDownLatch(1).await() } catch (e: InterruptedException) { throw IOException(e) }
        }
        override fun flush() {}
        override fun close() {}
        override fun timeout() = Timeout.NONE
    }
    @Test fun goesWholeAndAgain() {
        val bytes = ByteArray(200_001) { it.toByte() }
        val body = UploadBody(bytes)
        assertEquals(200_001L, body.contentLength())
        repeat(2) { assertArrayEquals(bytes, Buffer().also(body::writeTo).readByteArray()) }
    }
    @Test fun oneCutOffLeavesNoThreadAndNoVideo() {
        var bytes: ByteArray? = ByteArray(9_000_000)
        val video = WeakReference(bytes)
        val body = UploadBody(bytes!!); bytes = null
        val sink = Silent()
        val reader = thread(isDaemon = true) { runCatching { body.writeTo(sink.buffer()) } }
        assertTrue(sink.waits.await(5, TimeUnit.SECONDS))
        body.end()
        reader.join(5_000)
        assertFalse(reader.isAlive)
        for (i in 1..50) { if (video.get() == null) break; System.gc(); Thread.sleep(20) }
        assertNull(video.get())
        assertThrows(IOException::class.java) { body.writeTo(Buffer()) }
    }
    @Test fun itsEndDoesNotTouchAThreadThatIsDone() {
        val body = UploadBody(ByteArray(10))
        body.writeTo(Buffer()); body.end()
        assertFalse(Thread.interrupted())
    }
}
