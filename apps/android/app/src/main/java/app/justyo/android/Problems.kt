package app.justyo.android

import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import uniffi.yo.*

/** What a send that ended with [error] waits for (the core's one mapping, as iOS and the watches); null: it failed. */
internal fun waitOf(error: Throwable): ProductWait? = (error as? YoException)?.let(::productWaitOf)
/** The same for a photo or video in line here, or a Yo kept here, which goes by itself: also what failed only for now. */
internal fun mediaWaitOf(error: Throwable): ProductWait? = (error as? YoException)?.let(::productMediaWaitOf)

/** What on this phone itself is in the way: its clock or its full storage, which only the person can set right; null: nothing. */
internal fun phoneInTheWay(error: Throwable): ProductProblem? = (error as? YoException)?.let(::productProblemOf)?.takeIf(Problems::ofPhone)

/**
 * Whether [error] is only the end of an account this phone is signed out of: the session its action began in is [over]
 * (`Sessions.isOver`). Nothing of it is told, or done, to whoever is signed in now. A failed write is this
 * phone's own (the sign-out's, say).
 */
internal fun ofAccountBefore(error: Exception, over: Boolean) =
    over && (error is YoException || error is IllegalStateException)

/** [work] of Yo's own, which nobody asked for (the upkeep as it opens): what the hub did not do now goes with the next
 *  one and is no banner, as iOS's `Inbox.maintain`. An account taken over and a closed client are told on; a full storage
 *  has its hint. */
internal suspend fun unasked(work: suspend () -> Unit) {
    try { work() } catch (e: YoException) {
        if (e is YoException.Replaced || e is YoException.Closed) throw e
        StorageFull.failed(e)
    }
}

/**
 * Why a user action did not happen, said in the one banner floating over the list (the "Offline" line; offline wins, as the
 * core decides). Every action that needs the hub reports its failure here, never nowhere. The same problem shows once
 * (again: its clock starts over). One that goes by itself (no connection, the hub busy, waiting to send) stays until
 * the hub answers again or what waits went; any other hides after 6 s. A tap on the banner tries the newest one again.
 */
object Problems {
    private class Entry(val retry: (() -> Unit)?, var expiry: Job?)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    /** By problem: a core [ProductProblem], or this phone's own words ([say]). */
    private val active = LinkedHashMap<Any, Entry>()
    private val shown = MutableStateFlow<String?>(null)
    /** The banner's words now: the newest problem's. */
    val text = shown.asStateFlow()

    /** [stays]: until [resolve], for something that waits for it. */
    fun report(problem: ProductProblem, stays: Boolean = false, retry: (() -> Unit)? = null) = add(problem, stays || standing(problem), retry)
    internal fun ofPhone(problem: ProductProblem) = problem == ProductProblem.WRONG_CLOCK || problem == ProductProblem.STORAGE_FULL

    /** Stays until the hub answers: what goes by itself (the core's `passing`), and a wrong clock, which nothing
     *  corrects until the person sets it; the first request that goes through then (a 2xx) ends it. The full storage stays
     *  until there is room ([StorageFull.look]). */
    internal fun standing(problem: ProductProblem) = productProblemPassing(problem) || ofPhone(problem)

    /** What this phone itself lacks for an action (no screen lock), in its own words; it hides after 6 s as well,
     *  or [stays] until [unsay]. */
    fun say(text: String, stays: Boolean = false, retry: (() -> Unit)? = null) = add(text, stays, retry)
    /** What [say] told is over. */
    fun unsay(text: String) = synchronized(active) { active.remove(text)?.let { it.expiry?.cancel(); publish() }; Unit }

    private fun add(problem: Any, passing: Boolean, retry: (() -> Unit)?) = synchronized(active) {
        active.remove(problem)?.expiry?.cancel()
        val entry = Entry(retry, null)
        active[problem] = entry
        if (problem == ProductProblem.STORAGE_FULL) StorageFull.look()
        if (!passing) entry.expiry = scope.launch { delay(6000); resolve(problem, entry) }
        publish()
    }

    /** A failure as the person reads it: a core error by the core's own mapping, no answer as "No Connection". */
    fun report(error: Throwable, retry: (() -> Unit)? = null) {
        if (error is CancellationException) return
        // The phone's storage full: the hint, not "No Connection" for a failed write. At each action that failed so: only
        // writes nobody waits for tell once.
        if (StorageFull.failed(error)) return report(ProductProblem.STORAGE_FULL, retry = retry)
        report(problemOf(error), retry = retry)
    }

    fun problemOf(error: Throwable): ProductProblem = when (error) {
        is YoException -> productProblemOf(error)
        is java.io.IOException -> ProductProblem.NO_CONNECTION
        else -> ProductProblem.FAILED
    }

    fun resolve(problem: ProductProblem) = synchronized(active) {
        val entry = active.remove(problem) ?: return@synchronized
        entry.expiry?.cancel(); publish()
    }

    private fun resolve(problem: Any, entry: Entry) = synchronized(active) {
        if (active[problem] === entry) { active.remove(problem); publish() }
    }

    /** The hub answered (`status`): no connection and an unreachable hub are over; a 2xx also ends "Too Many Tries"
     *  and a wrong clock (a request signed and dated by it went through). */
    fun answered(status: Int) {
        if (status >= 500 || status == 429) return
        resolve(ProductProblem.NO_CONNECTION); resolve(ProductProblem.SERVER_UNREACHABLE)
        if (status in 200..299) { resolve(ProductProblem.TOO_MANY_TRIES); resolve(ProductProblem.WRONG_CLOCK) }
    }

    /** The banner tapped: the newest problem's own retry; false when it has none. */
    fun retry(): Boolean {
        val retry = synchronized(active) { top()?.let { active[it] }?.retry } ?: return false
        retry(); return true
    }

    /** Signed out: nothing of the account before is left to tell. */
    fun clear() = synchronized(active) {
        active.values.forEach { it.expiry?.cancel() }; active.clear(); publish()
    }

    /** The newest, but why something waits rather than that it does. */
    private fun top(): Any? = active.keys.lastOrNull().let { last ->
        if (last != ProductProblem.WAITING) last else active.keys.lastOrNull { it is ProductProblem && ofPhone(it) } ?: last
    }

    private fun publish() {
        shown.value = top()?.let { if (it is ProductProblem) productProblemText(it, Words) else it as String }
    }
}
