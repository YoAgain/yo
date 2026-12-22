package app.justyo.android

/**
 * Whether the push app really wakes Yo. The hub taking its address does not show it: ntfy chosen while it lay in the
 * background answers with an address, but Android lets its service start only once it is opened, and every wake is
 * lost (ntfy.sh `507`; the hub tells no app). The hub pushes for each Yo, also while Yo's own connection runs, so a
 * wake that came is the proof, and a Yo that came without one speaks against it. A wrong doubt costs little: the
 * connection runs until the next wake.
 */
internal data class WakeProof(
    /** The address the push app gave, and the one the hub took. */
    val endpoint: String? = null,
    val accepted: String? = null,
    /** The address a wake came through. */
    val proven: String? = null,
    /** When the last wake came, and since when a Yo is here without one (0: none). */
    val wokenAt: Long = 0,
    val owedAt: Long = 0,
) {
    /** Yo may let its own connection go. */
    val carries get() = endpoint != null && endpoint == accepted && endpoint == proven

    fun woken(now: Long): WakeProof =
        if (endpoint == null || endpoint != accepted) this else copy(proven = endpoint, wokenAt = now, owedAt = 0)

    /** A Yo taken in, sent at [sentAt] (by its sender's clock). */
    fun arrived(sentAt: Long, now: Long): WakeProof =
        if (!carries || owedAt != 0L || wokenAt >= sentAt || now - wokenAt in 0..GRACE) this else copy(owedAt = minOf(sentAt, now))

    /** A Yo's wake is [GRACE] late. */
    fun late(now: Long): Boolean = owedAt != 0L && now - owedAt >= GRACE

    fun doubted(): WakeProof = copy(proven = null, owedAt = 0)

    companion object {
        /** How long a wake may take after its Yo. */
        const val GRACE = 60_000L
    }
}
