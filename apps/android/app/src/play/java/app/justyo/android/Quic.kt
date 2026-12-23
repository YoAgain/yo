package app.justyo.android

import android.content.Context
import com.google.android.gms.net.CronetProviderInstaller
import com.google.net.cronet.okhttptransport.CronetInterceptor
import kotlin.concurrent.thread
import okhttp3.Interceptor
import org.chromium.net.CronetEngine
import org.chromium.net.CronetProvider
import org.chromium.net.ExperimentalCronetEngine

/**
 * HTTP/3 (QUIC, the hub's `alt-svc: h3`) through Cronet behind OkHttp: one engine per line, so the identified and the
 * anonymous line share no connection, socket or TLS session (spec 1.1). Nothing kept on disk (no storage path, no
 * cache), no 0-RTT. Cronet falls back to HTTP/2 itself where UDP does not get through. Until a native Cronet is there
 * (Google Play services, or the system's HttpEngine), and where none is, OkHttp's own HTTP/2.
 */
internal object Quic {
    /** Line 0 identified, 1 anonymous. */
    @Volatile private var lines: List<Line>? = null
    private class Line(val engine: CronetEngine, val interceptor: CronetInterceptor)
    /** An engine for one line; set once there is a provider to ask. */
    private var make: (() -> Line?)? = null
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

    fun interceptor(line: Int): Interceptor? = lines?.getOrNull(line)?.interceptor

    /** New engines: Cronet closes its connections only with the engine. OkHttp until they are there, so nothing that
     *  starts after this goes on an old connection. What is under way on the old ones ends there. */
    @Synchronized fun renew() {
        val make = make ?: return
        val old = lines.orEmpty()
        lines = null
        val mine = ++turn
        thread(name = "quic", isDaemon = true) {
            val made = mutableListOf<Line>()
            runCatching { repeat(2) { make()?.let(made::add) } }
                .onFailure { if (Lat.on) Lat.mark("quic: ${it.javaClass.simpleName}") }
            val used = synchronized(this) { (mine == turn && made.size == 2).also { if (it) lines = made } }
            end(if (used) old else old + made)
        }
    }

    /** Shut down once nothing is under way on it (it refuses before; a request lasts 70 s at most), and not at once: a
     *  request may just have taken it. */
    private fun end(old: List<Line>) {
        var left = old
        for (i in 1..90) {
            if (left.isEmpty()) return
            Thread.sleep(1_000)
            left = left.filterNot { line -> runCatching { line.engine.shutdown(); line.interceptor.close() }.isSuccess }
        }
    }

    /** A native Cronet's engine for one line, or null (only the fallback provider, which has no QUIC). */
    private fun line(context: Context): Line? {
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
        val engine = builder.build()
        return Line(engine, CronetInterceptor.newBuilder(engine).build())
    }
}
