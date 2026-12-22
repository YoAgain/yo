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
    val connectionRuns: Boolean
    /** False when Android refuses it (from the background). */
    fun startConnection(): Boolean
    fun stopConnection()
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
    private val ways = MutableStateFlow(if (phone.proof.carries) Way.PUSH else if (phone.connectionRuns) Way.CONNECTION else Way.NONE)
    val way: StateFlow<Way> = ways.asStateFlow()

    /** Yo opened, or the phone or the app restarted, with an account. */
    fun begin() = settle(opening = true) { copy(on = true) }

    fun signedOut() = settle { WakeProof(on = false) }

    /** The push app gave [token]; the same one again keeps its proof. */
    fun endpoint(token: String) = settle { if (token == endpoint) this else WakeProof(endpoint = token, on = on) }

    /** No address any more: the push app is gone, or refused or ended the registration. */
    fun lost() = settle { WakeProof(on = on) }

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

    /** Nothing new, but time passed, or Android started the connection by itself. */
    fun check() = settle { this }

    /** The connection ended, or Android refused it at its start ([refused]). */
    @Synchronized fun connectionEnded(refused: Boolean) {
        val proof = phone.proof
        if (proof.carries || !proof.on) return
        ways.value = Way.NONE
        if (refused) phone.hint(true)
    }

    @Synchronized private fun settle(looking: Boolean = false, opening: Boolean = false, event: WakeProof.() -> WakeProof) {
        val before = phone.proof
        val now = phone.now
        var proof = before.at(now).event()
        if (proof.late(now, phone.inFront)) proof = proof.doubted()
        if (proof != before) phone.proof = proof
        if (proof.owedAt != 0L && (looking || before.owedAt == 0L))
            phone.lookIn((WakeProof.GRACE - (now - proof.seenAt)).coerceAtLeast(1_000), again = looking)
        ways.value = when {
            !proof.on || proof.carries -> { phone.stopConnection(); if (proof.on) Way.PUSH else Way.NONE }
            phone.connectionRuns && !opening -> Way.CONNECTION
            // Opening, also while it runs: the start shows its notification again (`YoConnectionService`).
            phone.startConnection() || phone.connectionRuns -> Way.CONNECTION
            else -> Way.NONE
        }
        phone.hint(proof.on && ways.value == Way.NONE)
    }
}

/**
 * Whether the push app really wakes Yo. The hub taking its address does not show it: ntfy chosen while it lay in the
 * background answers with an address, but Android lets its service start only once it is opened, and every wake is
 * lost (ntfy.sh `507`; the hub tells no app). The hub pushes for each Yo, also while Yo's own connection runs, so a
 * wake that came is the proof, and a Yo that came without one speaks against it. A wrong doubt costs little: the
 * connection runs until the next wake. Times are the phone's clock, which may be set back (`at`).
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
    fun late(now: Long, inFront: Boolean): Boolean = carries && owedAt != 0L && now - (if (inFront) owedAt else seenAt) >= GRACE

    fun doubted(): WakeProof = copy(proven = null, owedAt = 0, seenAt = 0)

    companion object {
        /** How long a wake may take after its Yo. */
        const val GRACE = 60_000L
    }
}
