package app.justyo.android

import android.content.Context

/** F-Droid's build has no Google Play: no install referrer, and that is final. */
internal object InstallReferrer {
    fun read(context: Context, done: (referrer: String?, final: Boolean) -> Unit) = done(null, true)
}
