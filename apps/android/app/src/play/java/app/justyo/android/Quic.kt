package app.justyo.android

import android.content.Context
import com.google.android.gms.net.CronetProviderInstaller
import com.google.net.cronet.okhttptransport.CronetInterceptor
import java.net.URL
import java.util.concurrent.Executor
import kotlin.concurrent.thread
import okhttp3.Interceptor
import org.chromium.net.CronetEngine
import org.chromium.net.CronetProvider
import org.chromium.net.ExperimentalCronetEngine
import org.chromium.net.UrlRequest

/**
 * HTTP/3 (QUIC, the hub's `alt-svc: h3`) through Cronet behind OkHttp: one engine per line, so the identified and the
 * anonymous line share no connection, socket or TLS session (spec 1.1). Nothing kept on disk (no storage path, no
 * cache), no 0-RTT. Cronet falls back to HTTP/2 itself where UDP does not get through. Until a native Cronet is there
 * (Google Play services, or the system's HttpEngine), and where none is, OkHttp's own HTTP/2.
 */
internal object Quic {
    /** Line 0 identified, 1 anonymous. */
    private val lines = List(2) { LineEngine() }
    private val interceptors by lazy { lines.map { CronetInterceptor.newBuilder(it).build() } }
    /** An engine for one line; set once there is a provider to ask. */
    private var make: (() -> CronetEngine?)? = null
    private var turn = 0

    fun start(context: Context) {
        val app = context.applicationContext
        runCatching {
            CronetProviderInstaller.installProvider(app).addOnCompleteListener {
                // Without Play services' provider the system's HttpEngine may still be there.
                synchronized(this) { make = { line(app) } }
                renew()
            }
        }
    }

    fun interceptor(line: Int): Interceptor? = if (lines.getOrNull(line)?.open == true) interceptors[line] else null

    /** New engines: Cronet closes its connections only with the engine. OkHttp until they are there, so nothing that
     *  starts after this goes on an old connection. What is under way on the old ones ends there. */
    @Synchronized fun renew() {
        val make = make ?: return
        val old = lines.mapNotNull { line -> line.engine.takeIf { line.open } }
        lines.forEach { it.open = false }
        val mine = ++turn
        thread(name = "quic", isDaemon = true) {
            val made = mutableListOf<CronetEngine>()
            runCatching { repeat(2) { make()?.let(made::add) } }
                .onFailure { if (Lat.on) Lat.mark("quic: ${it.javaClass.simpleName}") }
            val used = synchronized(this) { (mine == turn && made.size == 2).also { if (it) lines.zip(made) { line, engine -> line.take(engine) } } }
            end(if (used) old else old + made)
        }
    }

    /** Shut down once nothing is under way on it (it refuses before; an upload lasts five minutes at most), and not at once: a
     *  request may just have taken it. */
    private fun end(old: List<CronetEngine>) {
        var left = old
        for (i in 1..330) {
            if (left.isEmpty()) return
            Thread.sleep(1_000)
            left = left.filterNot { engine -> runCatching { engine.shutdown() }.isSuccess }
        }
    }

    /** A native Cronet's engine for one line, or null (only the fallback provider, which has no QUIC). */
    private fun line(context: Context): CronetEngine? {
        if (CronetProvider.getAllProviders(context).none { it.isEnabled && it.name != CronetProvider.PROVIDER_NAME_FALLBACK }) {
            return null
        }
        // The best provider there is: a native one ranks above the fallback.
        val builder = ExperimentalCronetEngine.Builder(context)
        builder.enableQuic(true).enableHttp2(true)
            .enableHttpCache(ExperimentalCronetEngine.Builder.HTTP_CACHE_DISABLED, 0)
            .addQuicHint(Hub.host, 443, 443)
            // A replayable first flight never leaves: no 0-RTT (TLS or QUIC).
            .setExperimentalOptions("""{"QUIC":{"disable_tls_zero_rtt":true}}""")
        return builder.build()
    }
}

/** A line's Cronet as its interceptor knows it: the engine changes, the interceptor stays. Each interceptor has threads of
 *  its own that nothing ends, its `close` neither: one for each engine left up to four behind at every change. */
internal class LineEngine : CronetEngine() {
    @Volatile var engine: CronetEngine? = null
        private set
    /** Whether requests go here now, not to OkHttp. */
    @Volatile var open = false
    fun take(engine: CronetEngine) { this.engine = engine; open = true }
    /** Also as it is just being changed: the one before still takes it (`Quic.end`). */
    override fun newUrlRequestBuilder(url: String, callback: UrlRequest.Callback, executor: Executor): UrlRequest.Builder =
        (engine ?: throw java.io.IOException("no engine")).newUrlRequestBuilder(url, callback, executor)
    override fun getVersionString(): String = engine?.versionString.orEmpty()
    // Nothing else is asked of it.
    override fun shutdown() = throw UnsupportedOperationException()
    override fun startNetLogToFile(fileName: String, logAll: Boolean) = throw UnsupportedOperationException()
    override fun stopNetLog() = throw UnsupportedOperationException()
    override fun getGlobalMetricsDeltas(): ByteArray = throw UnsupportedOperationException()
    override fun openConnection(url: URL) = throw UnsupportedOperationException()
    override fun createURLStreamHandlerFactory() = throw UnsupportedOperationException()
}
