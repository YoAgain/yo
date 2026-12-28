package app.justyo.android

import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread
import okhttp3.Call
import okhttp3.MediaType
import okhttp3.OkHttpClient
import okhttp3.RequestBody
import okio.BufferedSink

/**
 * One photo's or video's way up: the upload, and at most once the same beside it on connections of its own, when the
 * first sends nothing any more while the hub answers there quickly ([Unanswered.Upload] looks). The first is never given
 * up for it, so a slow one that lives gets through as before; whichever the hub has first counts, the other ends. The same
 * photo under the same id: the hub keeps and counts it once. The core makes each (a signature and a ticket of its own), on
 * the thread it is called on: that is how [Transport] knows whose request it has ([current]).
 */
internal class UploadRace(private val again: () -> Unit) {
    /** One of the two. [lines]: the second's own connections. */
    inner class Way(val lines: Lines?) {
        val race get() = this@UploadRace
        val second get() = lines != null
        @Volatile var call: Call? = null
            set(value) { field = value; if (over) value?.cancel() }
        /** Ended here, not by the network: that says nothing about the hub or the nearest node. */
        @Volatile var over = false
            private set
        fun end() { over = true; call?.cancel() }
    }
    /** New connections: the signed and the anonymous requests never share one (spec 1). */
    class Lines(val signed: OkHttpClient, val anonymous: OkHttpClient) {
        fun close() = listOf(signed, anonymous).forEach { it.connectionPool.evictAll() }
    }

    private val first = Way(null)
    @Volatile private var beside: Way? = null
    @Volatile private var running: Thread? = null
    /** The first is done, or the second has it: no other begins. */
    private var done = false
    private var arrived = false
    /** What the second handed over so far. */
    val handed = AtomicLong()
    /** Whether one was begun beside it: never another. */
    val tried get() = beside != null
    val under get() = running != null

    /** The first upload, here; returns once either is at the hub. Throws what the first failed with if neither is. */
    fun run(upload: () -> Unit) {
        val failed = runCatching { on(first, upload) }.exceptionOrNull()
        val second = synchronized(this) { done = true; if (failed == null) beside?.end(); running }
        if (failed == null) return
        // The one beside it may still get there.
        second?.join()
        if (!synchronized(this) { arrived }) throw failed
    }

    /** The same beside it, on [lines]. */
    @Synchronized fun begin(lines: Lines) {
        if (done || tried) return lines.close()
        val way = Way(lines).also { beside = it }
        running = thread(name = "yo-upload-beside", isDaemon = true) {
            val went = runCatching { on(way, again) }.isSuccess
            synchronized(this) { running = null; if (went) { arrived = true; if (!done) first.end() } }
            lines.close()
        }
    }
    /** Nothing left the phone for so long that it hangs, and nobody gave it up ([Unanswered.Upload]): its place in the queue
     *  is wanted by others. */
    val silent = kotlinx.coroutines.CompletableDeferred<Unit>()
    val stopped get() = first.over
    /** Not wanted any more: both end. */
    @Synchronized fun stop() { done = true; first.end(); beside?.end() }
    /** The first sends again: the one beside it ends. */
    fun leave() { beside?.end() }

    private inline fun on(way: Way, work: () -> Unit) {
        current.set(way)
        try { work() } finally { current.remove() }
    }

    /** The second's photo: a first piece, then a second's wait. Handed over whole it would be in the phone's buffer at
     *  once, and the first, should it only have paused, could not be seen to go on. */
    internal inner class Trial(private val bytes: ByteArray, private val type: MediaType?, private val waitMs: Long = TRIAL_MS) : RequestBody() {
        override fun contentType() = type
        override fun contentLength() = bytes.size.toLong()
        /** Sent once: never by OkHttp again on another connection. */
        override fun isOneShot() = true
        override fun writeTo(sink: BufferedSink) {
            val piece = minOf(TRIAL, bytes.size)
            put(sink, 0, piece)
            if (piece < bytes.size) { sink.flush(); Thread.sleep(waitMs) }
            var at = piece
            while (at < bytes.size) { val n = minOf(TRIAL, bytes.size - at); put(sink, at, n); at += n }
            trial = false
        }
        private fun put(sink: BufferedSink, at: Int, n: Int) {
            if (at > 0) trial = false
            sink.write(bytes, at, n); handed.addAndGet(n.toLong())
        }
    }
    /** Until the second goes for good. */
    @Volatile var trial = true
        private set

    companion object {
        const val TRIAL = 32 * 1024
        const val TRIAL_MS = 1_000L
        /** What the first sends again within the trial to be left alone. */
        const val AGAIN = 16 * 1024L
        val current = ThreadLocal<Way>()
    }
}
