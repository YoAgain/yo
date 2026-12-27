package app.justyo.android

import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import uniffi.yo.*

/** A removal that did not happen, for who waits for it (the new device's place, [LinkConfirmSheet]). */
internal class NotRemoved(val problem: ProductProblem) : Exception(productProblemText(problem, Words))

/** The device taken out now; an error only where the hub still has it or cannot be asked. */
internal fun takenOut(taken: YoTakenOut) = when (taken) {
    is YoTakenOut.Gone -> Unit
    is YoTakenOut.Listed -> throw NotRemoved(taken.problem)
    is YoTakenOut.Unknown -> throw NotRemoved(ProductProblem.NO_CONNECTION)
}

/**
 * Settings › Devices › Remove: the device is off the list at the tap, its removal goes on here, one after the other, also
 * with the page closed, and with the next start if Yo ended meanwhile. The core has the rules ([DeviceRemovals]): only the
 * hub's own list says that one failed; without a connection it is still under way. As iOS's `RemovedDevices`.
 */
internal class RemovedDevices(
    private val scope: CoroutineScope,
    /** One try with the account's client now; null: signed out. */
    private val take: suspend (YoRemoval) -> YoTakenOut?,
    private val read: () -> String?,
    private val write: (String?) -> Unit,
    /** What failed, with the page closed: said until tapped ([retry]) or [unsay]. */
    private val say: (YoRemovalFailed, retry: () -> Unit) -> Unit,
    private val unsay: () -> Unit,
    private val wentOut: () -> Unit,
    /** The pause (ms) before the next try, over early once woken. */
    private val rest: suspend (Long, suspend () -> Unit) -> Unit = { ms, woken -> withTimeoutOrNull(ms) { woken() } },
) {
    @Volatile private var removals: DeviceRemovals? = null
    private var user: String? = null
    private var job: Job? = null
    private val woken = MutableStateFlow(0)
    private val count = MutableStateFlow(0)
    /** Counts what became of a removal: the pages look again. */
    val changes = count.asStateFlow()

    /** The account is open: what was under way goes on now, what failed unseen is told. */
    @Synchronized fun open(account: String) {
        if (user != account) {
            job?.cancel(); job = null
            removals = DeviceRemovals.open(account, read()); user = account
            count.value++
        }
        tell()
        go()
    }

    /** Signed out. */
    @Synchronized fun close() {
        job?.cancel(); job = null
        removals = null; user = null
        write(null); unsay()
        count.value++
    }

    /** Of [account], the one signed in: also right after its sign-in, with nothing opened yet. */
    @Synchronized fun remove(account: String, device: YoDevice, name: String) {
        open(account)
        removals?.add(device.number, device.createdAtMs, name)
        changed(); go()
    }

    /** The hub's list without those going. */
    fun shown(devices: List<YoDevice>): List<YoDevice> = removals?.shown(devices) ?: devices
    fun gone(device: YoDevice) = removals?.gone(device.number, device.createdAtMs) == true
    fun failed(device: YoDevice) = removals?.failed(device.number, device.createdAtMs) == true
    /** Still under way without a connection. */
    fun waiting(): List<String> = removals?.waiting().orEmpty()

    /** What failed, for the page that is open: seen with it. */
    @Synchronized fun seen(): YoRemovalFailed? {
        val failed = removals?.untold()?.lastOrNull() ?: return null
        removals?.told(); unsay(); changed()
        return failed
    }

    private fun tell() {
        val failed = removals?.untold()?.lastOrNull() ?: return
        say(failed) { retry() }
    }

    @Synchronized private fun retry() {
        val now = removals ?: return
        now.untold().forEach { now.add(it.removal.number, it.removal.createdAtMs, it.removal.name) }
        unsay(); changed(); go()
    }

    private fun changed() { write(removals?.saved()); count.value++ }

    @Synchronized private fun go() {
        woken.value++
        if (job?.isActive == true) return
        job = scope.launch { work() }
    }

    @Synchronized private fun next(now: DeviceRemovals): YoRemoval? {
        val next = if (removals === now) now.next() else null
        if (next == null) job = null
        return next
    }

    private suspend fun work() {
        val now = removals ?: return
        while (true) {
            val seen = woken.value
            val next = next(now) ?: return
            val taken = try { take(next) } catch (e: CancellationException) { throw e }
                catch (_: Exception) { YoTakenOut.Unknown }
            val wait = synchronized(this) {
                if (removals !== now) return
                if (taken == null) { job = null; return }
                val wait = now.tried(next, taken)
                changed(); tell()
                wait.toLong()
            }
            if (taken is YoTakenOut.Gone) wentOut()
            if (wait > 0) rest(wait) { woken.first { it != seen } }
        }
    }

    companion object { const val KEY = "device-removals" }
}
