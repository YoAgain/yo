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

    /** Takes the renewal, at once with the tap: false while one runs. `renew` follows. */
    fun begin(): Boolean {
        while (true) {
            val now = state.value
            if (now == Renewal.Running) return false
            if (state.compareAndSet(now, Renewal.Running)) return true
        }
    }

    /** Its result was shown, or is another account's by now. */
    fun seen() = state.update { if (it == Renewal.Running) it else Renewal.Idle }

    /** The token there is now to the hub; the one it has then, null if none. */
    suspend fun send(): String? = turn.withLock {
        val now = token(false)
        if (now == null) { none(); return@withLock null }
        if (!register(now, false)) return@withLock null
        state.update { if (it is Renewal.Failed) Renewal.Idle else it } // made up for
        now
    }

    /** After `begin`. Throws what failed, for the banner. */
    suspend fun renew() {
        var result: Renewal = Renewal.Idle
        try {
            turn.withLock {
                try {
                    val new = token(true)
                    result = if (new != null && register(new, true)) Renewal.Done else Renewal.Failed(null)
                } catch (e: CancellationException) { throw e } catch (e: Exception) {
                    result = Renewal.Failed(e)
                    unsure()
                    throw e
                }
            }
        } finally { state.value = result }
    }
}
