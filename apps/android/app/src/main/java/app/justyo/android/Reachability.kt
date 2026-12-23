package app.justyo.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** "Offline" as iOS says it (`Availability`): no network, or the hub not reached, for [after] ms on end (a first second
 *  without is nothing). [changed]: it came or went. Times are [clock]'s (System.nanoTime). */
internal class Reachability(
    private val scope: CoroutineScope,
    private val after: Long = 4000,
    private val clock: () -> Long = System::nanoTime,
    private val changed: (Boolean) -> Unit,
) {
    /** No network. */
    @Volatile var local = false
        private set
    /** The hub not reached. */
    @Volatile var remote = false
        private set
    @Volatile var offline = false
        private set
    private var pending: Job? = null
    /** Counts the timers begun and ended: one cancelled as it ran out may still wait for the lock ([late]). */
    private var timer = 0
    /** Back in front or on another network, and the start of the newest request that was answered: a failure of a
     *  request from before either is its old connection's and says nothing. The long poll from before a return
     *  or a network change fails late, and set "Offline" until the next one's answer, 25 s on. */
    private var since: Long? = null
    private var lastSuccess: Long? = null

    /** A request started at [started] was answered ([ok]) or not. */
    @Synchronized fun reached(ok: Boolean, started: Long) {
        if (ok) lastSuccess = lastSuccess?.let { if (started - it > 0) started else it } ?: started
        else if (listOfNotNull(since, lastSuccess).any { started - it < 0 }) return
        if (remote != ok) return
        remote = !ok; settle()
    }
    @Synchronized fun network(available: Boolean) {
        local = !available
        if (available) { since = clock(); remote = false }
        settle()
    }
    /** The hub is there, whatever else is wrong (the phone's clock). */
    @Synchronized fun there() { if (remote) { remote = false; settle() } }
    @Synchronized fun foreground() {
        since = clock(); remote = false
        stop(); show(false); settle()
    }
    /** How long the inbox may wait at the hub: not at all while the last try [failed] or the hub counts as not reached
     *  (as iOS), so "Offline" goes with the hub's first answer, not at the end of a 25 s wait. */
    fun inboxWait(failed: Boolean): ULong = if (failed || remote) 0u else 25u

    private fun settle() {
        if (!local && !remote) { stop(); show(false); return }
        if (offline || pending?.isActive == true) return
        val mine = ++timer
        pending = scope.launch { delay(after); late(mine) }
    }
    private fun stop() { timer++; pending?.cancel(); pending = null }
    @Synchronized private fun late(mine: Int) { if (mine == timer) show(local || remote) }
    private fun show(now: Boolean) { if (offline != now) { offline = now; changed(now) } }
}

/** The banner tapped, by what it says now: "Offline" connects again, the clock's words open the date settings, any other
 *  problem is tried again. Nothing while it fades out ([banner] null): its [retry] would send every "Not Sent". */
internal fun bannerTap(banner: String?, clock: String, reconnect: () -> Unit, date: () -> Unit, retry: () -> Unit) = when (banner) {
    null -> Unit
    "Offline" -> reconnect()
    clock -> date()
    else -> retry()
}
