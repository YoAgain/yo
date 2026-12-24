package app.justyo.android

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** What `PushWays` needs of the phone (`Push`, or a test's). */
internal interface PushPhone {
    /** Kept across restarts. */
    var proof: WakeProof
    val now: Long
    /** Yo is open: Android lets the connection start. */
    val inFront: Boolean
    /** The push app was force-stopped (or never opened): Android delivers it nothing until it is opened. */
    val pushAppStopped: Boolean
    /** False when Android refuses it (from the background). Granted, it starts later: `connectionStarted`, or
     *  `connectionRefused` after all. */
    fun startConnection(): Boolean
    /** Ends it later (`connectionEnded`); a start after this is a new one. */
    fun stopConnection()
    /** The running connection's notification again: Android held it back while notifications were not allowed. */
    fun showConnection()
    /** Asks to open Yo, or takes that away. */
    fun hint(show: Boolean)
    /** Calls `look` in [ms]; [again]: asked for by the look running now. */
    fun lookIn(ms: Long, again: Boolean)
}

/**
 * The one place that decides what wakes Yo (floss). Every event (Yo opened, a wake, an address, a restart, a look into
 * the inbox) says what it knows and ends in `settle`, which starts or stops the connection, shows or takes away the
 * hint, and sets `way`, which Status reads. One at a time.
 */
internal class PushWays(private val phone: PushPhone) {
    private enum class Connection { OFF, STARTING, ON }
    /** As asked for, not as Android is: one told to stop is off, though it ends only later. */
    private var connection = Connection.OFF
    private val ways = MutableStateFlow(if (phone.proof.carries) Way.PUSH else Way.NONE)
    val way: StateFlow<Way> = ways.asStateFlow()

    /** Yo opened, or the phone or the app restarted (its notifications are gone then), with an account. */
    fun begin() = settle(opening = true) { copy(on = true, hinted = hinted && phone.inFront) }

    fun signedOut() = settle { WakeProof(on = false) }

    /** The push app gave [token]; the same one again keeps its proof. */
    fun endpoint(token: String) = settle { if (token == endpoint) this else WakeProof(endpoint = token, on = on, hinted = hinted) }

    /** No address any more: the push app is gone, or refused or ended the registration. */
    fun lost() = settle { WakeProof(on = on, hinted = hinted) }

    /** The hub has [token]: from here on a wake proves it. */
    fun accepted(token: String) = settle { copy(accepted = token) }

    /** The hub takes no such address (any more). */
    fun refused() = settle { copy(accepted = null) }

    /** The push app says it cannot wake Yo for now. */
    fun unavailable() = settle { doubted() }

    fun woken() = settle { woken(phone.now) }

    fun arrived(sentAt: Long) = settle { arrived(sentAt, phone.now) }

    /** Whether a Yo's wake came after all; else, asked too early (the phone's clock was set back), again later. */
    fun look() = settle(looking = true) { this }

    /** Nothing new, but time passed. */
    fun check() = settle { this }

    /** The connection is up: asked for, or started again by Android. No longer needed, it ends now. */
    @Synchronized fun connectionStarted() { connection = Connection.ON; check() }

    /** Android granted the start and refuses the connection now (battery restricted): not tried again at once. */
    @Synchronized fun connectionRefused() { connection = Connection.OFF; present(phone.proof, if (phone.proof.carries) Way.PUSH else Way.NONE) }

    /** The connection ends itself, without an account to connect: nothing to ask for. */
    @Synchronized fun connectionLeft() { connection = Connection.OFF; ways.value = Way.NONE }

    /** The connection is down. Told to end, that is no news, nor with the next one on its way; else it is needed again. */
    @Synchronized fun connectionEnded() {
        if (connection != Connection.ON) return
        connection = Connection.OFF
        check()
    }

    @Synchronized private fun settle(looking: Boolean = false, opening: Boolean = false, event: WakeProof.() -> WakeProof) {
        val before = phone.proof
        val now = phone.now
        val inFront = phone.inFront
        var proof = before.at(now).event()
        if (proof.late(now, inFront) || proof.carries && phone.pushAppStopped) proof = proof.doubted()
        // Opened, sooner than closed: the minute runs from when the Yo was sent.
        if (proof.owedAt != 0L && (looking || before.owedAt == 0L || opening && inFront))
            phone.lookIn((WakeProof.GRACE - (now - proof.since(inFront))).coerceAtLeast(1_000), again = looking)
        present(proof, when {
            !proof.on -> { drop(); Way.NONE }
            proof.carries -> { drop(); Way.PUSH }
            connection != Connection.OFF -> {
                // Never started again while on: if Android ended it just now, that start is a new one, and a stop
                // before it is up ends the app. `connectionEnded` starts it.
                if (opening && connection == Connection.ON) phone.showConnection()
                Way.CONNECTION
            }
            phone.startConnection() -> { connection = Connection.STARTING; Way.CONNECTION }
            else -> Way.NONE
        })
    }

    /** One still starting ends once it is up (`connectionStarted`): stopped before, Android ends the app. */
    private fun drop() {
        if (connection != Connection.ON) return
        connection = Connection.OFF
        phone.stopConnection()
    }

    /** Asks once while neither wakes Yo: the notification swiped away stays away. */
    private fun present(proof: WakeProof, way: Way) {
        val ask = proof.on && way == Way.NONE
        if (!ask) phone.hint(false) else if (!proof.hinted) phone.hint(true)
        val next = proof.copy(hinted = ask)
        if (next != phone.proof) phone.proof = next
        ways.value = way
    }
}

/**
 * Whether the push app really wakes Yo. The hub taking its address does not show it: ntfy chosen while it lay in the
 * background answers with an address, but Android lets its service start only once it is opened, and every wake is
 * lost (ntfy.sh `507`; the hub tells no app). The hub pushes for each Yo, also while Yo's own connection runs, so a
 * wake that came is the proof, and a Yo that came without one speaks against it. A wrong doubt costs little: the
 * connection runs until the next wake. A push app that is stopped wakes nothing, whatever it proved before.
 * Times are the phone's clock, which may be set back (`at`).
 */
internal data class WakeProof(
    /** The address the push app gave, and the one the hub took. */
    val endpoint: String? = null,
    val accepted: String? = null,
    /** The address a wake came through. */
    val proven: String? = null,
    /** When the last wake came (0: none, or unknown). */
    val wokenAt: Long = 0,
    /** A Yo is here without its wake: when it was sent, and when it was found (0: none). */
    val owedAt: Long = 0,
    val seenAt: Long = 0,
    /** Signed in. */
    val on: Boolean = true,
    /** The notification asked to open Yo, and nothing has woken it since. */
    val hinted: Boolean = false,
) {
    /** Yo may let its own connection go. */
    val carries get() = on && endpoint != null && endpoint == accepted && endpoint == proven

    /** After the clock was set back, a time still to come says nothing: the wake is unknown, the minute starts anew. */
    fun at(now: Long): WakeProof =
        copy(wokenAt = if (wokenAt > now) 0 else wokenAt, owedAt = minOf(owedAt, now), seenAt = minOf(seenAt, now))

    fun woken(now: Long): WakeProof =
        if (endpoint == null || endpoint != accepted) this else copy(proven = endpoint, wokenAt = now, owedAt = 0, seenAt = 0)

    /** A Yo taken in, sent at [sentAt] (by its sender's clock). */
    fun arrived(sentAt: Long, now: Long): WakeProof =
        if (!carries || owedAt != 0L || wokenAt >= sentAt || now - wokenAt in 0..GRACE) this
        else copy(owedAt = minOf(sentAt, now).coerceAtLeast(1), seenAt = now)

    /** A Yo's wake is [GRACE] late. With Yo open, since the Yo was sent: the connection can start now, and maybe not a
     *  minute later. Closed, since it was found: a phone just online again gives the push app that minute. */
    fun late(now: Long, inFront: Boolean): Boolean = carries && owedAt != 0L && now - since(inFront) >= GRACE

    fun since(inFront: Boolean): Long = if (inFront) owedAt else seenAt

    fun doubted(): WakeProof = copy(proven = null, owedAt = 0, seenAt = 0)

    companion object {
        /** How long a wake may take after its Yo. */
        const val GRACE = 60_000L
    }
}
