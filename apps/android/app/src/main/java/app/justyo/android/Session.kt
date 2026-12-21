package app.justyo.android

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** An account signed in on this phone: its client and its number, never one without the other. An action takes it once,
 *  as it starts, and passes it along. */
class Session<C : Any> internal constructor(val id: Long, val client: C)

/** The one signed in now (null: signed out), published in one write: no reader pairs one account's client with another's
 *  number. */
class Sessions<C : Any> {
    @Volatile var now: Session<C>? = null
        private set
    private var last = 0L
    /** The account's turn: sign-ins, sign-outs and what must not overlap them. */
    val turn = Mutex()

    @Synchronized fun begin(client: C) { now = Session(++last, client) }
    /** The same session with its client opened again. */
    @Synchronized fun reopened(client: C) { now = now?.let { Session(it.id, client) } }
    /** Signed out; the client it had. */
    @Synchronized fun end(): C? = now?.client.also { now = null }

    fun isNow(session: Session<C>) = now?.id == session.id

    /** The number of the session an action starting now is of: the one here, or before any (a cold start, a sign-in) the
     *  next one to begin. */
    @get:Synchronized val origin: Long get() = now?.id ?: (last + 1)
    /** The session of that number was here and is not any more. */
    @Synchronized fun isOver(origin: Long) = last >= origin && now?.id != origin

    /** [work] signs out, in the account's turn. [only]: for an error of that session (`origin`; its hub's `410`); with it
     *  over by then, nothing. */
    suspend fun signOut(only: Long?, work: suspend () -> Unit) =
        turn.withLock { if (only == null || !isOver(only)) work() }
}
