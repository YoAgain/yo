package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** The push token's way to the hub, one at a time: getting the token and registering it are one turn. Apart, a second
 *  renewal deleted the token of the first, which then put it at the hub over the valid one: Status said Ready, no push
 *  came. The work a new token starts (`YoWork`) takes the same turn. */
internal class PushRegistration(
    /** The token there is; `renew`: the one there is deleted and a new one made. Null: none. */
    private val token: (renew: Boolean) -> String?,
    /** To the hub; whether it has it. `again`: even if it was given this one before. */
    private val register: suspend (token: String, again: Boolean) -> Boolean,
    /** There is no token. */
    private val none: suspend () -> Unit,
    /** A renewal failed: the token the hub has may be deleted. */
    private val unsure: suspend () -> Unit,
    /** The session a renewal was tapped in is over. */
    private val over: (Long) -> Boolean = { false },
) {
    /** The renewal of Settings › Status, kept here: the page may be left and opened again while it runs. */
    sealed interface Renewal {
        data object Idle : Renewal
        data object Running : Renewal
        data object Done : Renewal
        /** `error` null: no token, or the hub did not take it. */
        data class Failed(val error: Exception?) : Renewal
    }

    private val turn = Mutex()
    private val state = MutableStateFlow<Renewal>(Renewal.Idle)
    val renewal: StateFlow<Renewal> get() = state

    /** The session whose renewal the state tells of. */
    private var holder: Long? = null

    /** Takes the renewal for the session [of], at once with the tap: false while one runs. `renew` follows. */
    @Synchronized fun begin(of: Long = 0): Boolean {
        if (state.value == Renewal.Running) return false
        holder = of; state.value = Renewal.Running
        return true
    }
    @Synchronized private fun ended(of: Long, result: Renewal) { if (holder == of) state.value = result }
    /** Signed out: one still running tells the next account nothing, and does not keep it from its own. */
    @Synchronized fun signedOut() { holder = null; state.value = Renewal.Idle }

    /** Its result was shown. */
    fun seen() = state.update { if (it == Renewal.Running) it else Renewal.Idle }

    /** The token there is now to the hub; the one it has then, null if none. */
    suspend fun send(): String? = turn.withLock {
        val now = token(false)
        if (now == null) { none(); return@withLock null }
        if (!register(now, false)) return@withLock null
        state.update { if (it is Renewal.Failed) Renewal.Idle else it } // made up for
        now
    }

    /** After `begin`. Throws what failed, for the banner; nothing once the session is over (the next one's own work has the
     *  turn after it, with the token there is then). */
    suspend fun renew(of: Long = 0) {
        var result: Renewal = Renewal.Idle
        try {
            turn.withLock {
                if (over(of)) return
                try {
                    val new = token(true)
                    if (over(of)) return
                    result = if (new != null && register(new, true)) Renewal.Done else Renewal.Failed(null)
                } catch (e: CancellationException) { throw e } catch (e: Exception) {
                    if (over(of)) return
                    result = Renewal.Failed(e)
                    unsure()
                    throw e
                }
            }
        } finally { ended(of, result) }
    }
}
