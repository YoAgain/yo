package app.justyo.android

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.yo.YoException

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
    /** Since when there is no network. */
    private var lost = 0L

    /** A request started at [started] was answered ([ok]) or not. */
    @Synchronized fun reached(ok: Boolean, started: Long) {
        if (ok) lastSuccess = lastSuccess?.let { if (started - it > 0) started else it } ?: started
        else if (listOfNotNull(since, lastSuccess).any { started - it < 0 }) return
        val back = ok && found(started)
        if (remote != ok && !back) return
        remote = !ok; settle()
    }
    @Synchronized fun network(available: Boolean) {
        local = !available
        if (!available) lost = clock()
        if (available) { since = clock(); remote = false }
        settle()
    }
    /** The hub is there, whatever else is wrong (the phone's clock): a request started at [started] came to it. */
    @Synchronized fun there(started: Long) { if (found(started) || remote) { remote = false; settle() } }
    /** A request begun after the network went was answered: there is one, though Android did not tell. */
    private fun found(started: Long): Boolean = (local && started - lost >= 0).also { if (it) local = false }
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

/** The inbox's waits between tries that failed. In front as iOS: 1 s, then every 5 s, so "Offline" goes within seconds of
 *  the hub's return, however long it was away. With the connection kept in the background: doubling to 30 s. Each a
 *  fifth shorter or longer by chance: after an outage the phones do not all come back at once. The hub's limit (`429`)
 *  comes first: 5 s, doubling to a minute (what its `Retry-After` names the core holds back itself). Without any network
 *  its coming ends the wait; a try a minute, should Android not tell. For new senders the hub does not name yet
 *  ([parkedWait]) as long as the core says, never longer each time: no try failed. */
internal class InboxWaits(private val random: (Long) -> Long = { kotlin.random.Random.nextLong(it + 1) }) {
    private var tries = 0
    private var limits = 0
    private var failed = false
    /** The hub answered; whether a try had failed since it last did. */
    fun answered(): Boolean { tries = 0; limits = 0; return failed.also { failed = false } }
    fun next(front: Boolean, limited: Boolean = false, network: Boolean = true, parked: Long? = null): Long {
        if (parked != null) { tries = 0; limits = 0; return parked }
        failed = true
        if (limited) return (5_000L shl limits++.coerceAtMost(4)).coerceAtMost(60_000L)
        limits = 0
        if (!network) return 60_000L
        tries++
        val wait = if (front) (if (tries == 1) 1_000L else 5_000L) else (1_000L shl (tries - 1).coerceAtMost(5)).coerceAtMost(30_000L)
        return wait * 4 / 5 + random(wait * 2 / 5)
    }
}

/** When the inbox is worth asking again after [e], if it is only this: more new senders wrote than the hub names in a
 *  minute, and theirs wait there; [due] is the core's word for it (`deferredDueMs`). 2 s to a minute, as a friend's Yo may
 *  be behind theirs. Nothing failed, and nobody is told. Null: any other trouble. */
internal fun parkedWait(e: Exception, due: () -> ULong?): Long? =
    if (e is YoException.Refused && e.status.toInt() == 429) due()?.coerceIn(2_000uL, 60_000uL)?.toLong() else null

/** The banner tapped, by what it says now: "Offline" connects again, the clock's words open the date settings, any other
 *  problem is tried again. Nothing while it fades out ([banner] null): its [retry] would send every "Not Sent". */
internal fun bannerTap(banner: String?, clock: String, reconnect: () -> Unit, date: () -> Unit, retry: () -> Unit) = when (banner) {
    null -> Unit
    "Offline" -> reconnect()
    clock -> date()
    else -> retry()
}
