package app.justyo.android

import uniffi.yo.UndeliveredFile
import uniffi.yo.YoClient
import uniffi.yo.YoEvent
import uniffi.yo.YoUndelivered

/** What nobody got (the core's rule), of the account signed in, sealed in the vault. It belongs to that account's client:
 *  work still running for one signed out meanwhile finds none and writes none, so nothing of it reaches the next one. */
class UndeliveredYos(
    private val sessions: Sessions<YoClient>,
    private val vault: Secrets,
    private val open: (ByteArray?, UndeliveredFile) -> YoUndelivered = { saved, file ->
        YoUndelivered(saved, file, System.currentTimeMillis().toULong())
    },
) {
    private var owner: YoClient? = null
    private var kept: YoUndelivered? = null

    /** None: [c] is signed out. */
    @Synchronized fun of(c: YoClient?): YoUndelivered? {
        if (c == null || sessions.now?.client !== c) return null
        if (owner !== c) { kept = open(vault.read(NAME), Paper(c)); owner = c }
        return kept
    }

    /** Every batch of events, before the core may forget them; also none: what waited may have gone. False: a Yo that went
     *  nowhere could not be noted (no room, signed out), its event is to come again. */
    fun took(events: List<YoEvent>, c: YoClient): Boolean {
        val kept = of(c) ?: return false
        return events.isEmpty() && !kept.due() || kept.took(events, c, System.currentTimeMillis().toULong())
    }

    /** The core writes it with every change. */
    private inner class Paper(private val of: YoClient) : UndeliveredFile {
        override fun write(kept: ByteArray): Boolean = try {
            sessions.ifNow(of) { vault.write(NAME, kept) } != null
        } catch (e: Exception) {
            if (!StorageFull.failed(e)) android.util.Log.w("Yo", "undelivered not saved: ${e::class.simpleName}")
            false
        }
    }

    private companion object { const val NAME = "undelivered" }
}
