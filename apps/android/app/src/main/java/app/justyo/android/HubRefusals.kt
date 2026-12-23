package app.justyo.android

/**
 * Whether the hub no longer takes this device: it answers each signed request with 401, for a device it does not know as
 * for a signature it does not take. One says nothing (a clock, a signature seen before, a hub just put back), so only
 * many in a row over a long time count, also over restarts of Yo; an answer to this device ends them. iOS:
 * HubRefusals.swift. [user]: another account's count for nothing.
 */
internal data class HubRefusals(val user: String, val count: Int = 0, val first: Long = 0) {
    /** One more in a row. A clock put back starts anew. */
    fun refused(now: Long): HubRefusals =
        if (count == 0 || now < first) copy(count = 1, first = now) else copy(count = count + 1)
    fun lasts(now: Long): Boolean = count >= LEAST && now - first >= LASTING_MS
    fun text(): String = "$count $first $user"

    companion object {
        const val LEAST = 10
        const val LASTING_MS = 30 * 60_000L
        fun of(text: String?): HubRefusals? {
            val parts = text?.split(" ", limit = 3)?.takeIf { it.size == 3 } ?: return null
            return HubRefusals(parts[2], parts[0].toIntOrNull() ?: return null, parts[1].toLongOrNull() ?: return null)
        }
    }
}

/** What the person can do then: sign in again with the account Block Store holds, or sign out and use a key. */
enum class Refused { CAN_SIGN_IN, NEEDS_KEY }
