package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/**
 * One send and what follows it. Only [send] itself can fail as a send ([failed]: "Not Sent", kept for a tap). Once it
 * returned the Yo is with the core or the hub: whatever [went] cannot do any more (the list not saved on a full phone)
 * goes to [after] and never makes it unsent, or the tap on "Not Sent" would send it twice.
 * [anew]: stopped, it is run once more by itself (a widget tap's work): then a failure is not kept for a tap as well.
 */
internal suspend fun <T> sendOnce(send: suspend () -> T, failed: suspend (Exception) -> Unit, went: suspend (T) -> Unit,
    after: suspend (Exception) -> Unit, anew: Boolean = false) {
    val sent = try { send() } catch (e: CancellationException) { throw e } catch (e: Exception) {
        if (anew) currentCoroutineContext().ensureActive()
        failed(e); return
    }
    try { went(sent) } catch (e: CancellationException) { throw e } catch (e: Exception) { after(e) }
}
