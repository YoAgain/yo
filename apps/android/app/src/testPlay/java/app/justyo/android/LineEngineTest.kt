package app.justyo.android

import java.net.URL
import java.util.concurrent.Executor
import org.chromium.net.CronetEngine
import org.chromium.net.UrlRequest
import org.junit.Assert.*
import org.junit.Test

/** The engine under a line's interceptor changes; the interceptor, and its threads, stay. */
class LineEngineTest {
    private class Asked(val by: Engine) : RuntimeException()
    private class Engine : CronetEngine() {
        override fun newUrlRequestBuilder(url: String, callback: UrlRequest.Callback, executor: Executor) = throw Asked(this)
        override fun getVersionString() = "1"
        override fun shutdown() = Unit
        override fun startNetLogToFile(fileName: String, logAll: Boolean) = Unit
        override fun stopNetLog() = Unit
        override fun getGlobalMetricsDeltas() = ByteArray(0)
        override fun openConnection(url: URL) = throw UnsupportedOperationException()
        override fun createURLStreamHandlerFactory() = throw UnsupportedOperationException()
    }
    private object Nothing : UrlRequest.Callback() {
        override fun onRedirectReceived(r: UrlRequest?, i: org.chromium.net.UrlResponseInfo?, url: String?) = Unit
        override fun onResponseStarted(r: UrlRequest?, i: org.chromium.net.UrlResponseInfo?) = Unit
        override fun onReadCompleted(r: UrlRequest?, i: org.chromium.net.UrlResponseInfo?, b: java.nio.ByteBuffer?) = Unit
        override fun onSucceeded(r: UrlRequest?, i: org.chromium.net.UrlResponseInfo?) = Unit
        override fun onFailed(r: UrlRequest?, i: org.chromium.net.UrlResponseInfo?, e: org.chromium.net.CronetException?) = Unit
    }
    private fun asked(line: LineEngine) =
        (runCatching { line.newUrlRequestBuilder("https://a", Nothing) { it.run() } }.exceptionOrNull() as? Asked)?.by

    @Test fun requestsGoToTheNewestEngine() {
        val line = LineEngine(); val first = Engine(); val second = Engine()
        assertFalse(line.open); assertNull(asked(line))
        line.take(first); assertTrue(line.open); assertSame(first, asked(line))
        line.open = false
        assertSame("one that began as it changed", first, asked(line))
        line.take(second); assertSame(second, asked(line))
    }
}
