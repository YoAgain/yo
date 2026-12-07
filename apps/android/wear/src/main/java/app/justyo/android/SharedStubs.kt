package app.justyo.android

import okhttp3.Interceptor

/** Minimal wear-side stubs for phone-only hooks referenced by shared Transport.kt and Storage.kt. */
internal object Quic {
    fun interceptor(line: Int): Interceptor? = null
}

internal object Lat {
    const val on = false
    fun mark(what: String) {}
}

internal object Problems {
    fun answered(status: Int) {}
}

/** The phone's stuck-"Offline" trail (StuckOffline.kt): the watch keeps none, so its hooks stay unset. */
internal object HubTrail {
    @Volatile var note: ((String) -> Unit)? = null
    @Volatile var started: ((String, String, String) -> Int)? = null
    @Volatile var ended: ((Int, String) -> Unit)? = null
}

internal object Repository {
    const val REFERRER_READ = "install-referrer-read"
}
