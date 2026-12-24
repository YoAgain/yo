package app.justyo.android

import java.io.IOException
import okhttp3.RequestBody
import okio.BufferedSink

/** A photo or video on its way up, let go once its request ended ([end]). Cronet's bridge to OkHttp reads it on a thread of
 *  its own, and one cut off leaves that thread waiting for good: with the whole video, until the app had no memory left. */
internal class UploadBody(bytes: ByteArray) : RequestBody() {
    private val size = bytes.size
    private var bytes: ByteArray? = bytes
    private var writer: Thread? = null
    override fun contentType() = null
    override fun contentLength() = size.toLong()
    /** In pieces: written whole, the sink would hold a second copy of all of it. */
    override fun writeTo(sink: BufferedSink) {
        val from = synchronized(this) { bytes?.also { writer = Thread.currentThread() } } ?: throw IOException("ended")
        try {
            var at = 0
            while (at < size) { val n = minOf(PIECE, size - at); sink.write(from, at, n); at += n }
        } finally { synchronized(this) { writer = null } }
    }
    @Synchronized fun end() { bytes = null; writer?.interrupt(); writer = null }
    private companion object { const val PIECE = 64 * 1024 }
}
