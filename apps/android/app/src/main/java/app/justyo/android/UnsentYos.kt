package app.justyo.android

import org.json.JSONArray
import org.json.JSONObject

/** Yos that did not go, by target: the bar says "Not Sent · Tap to Retry" until a tap sent them. Those the core could not
 *  take without a network ([offline]) are never that: they wait and go by themselves. With the widget taps
 *  (their work's ids) whose Yo is one of them, in the same write: that work run anew leaves the Yo to the bar's tap.
 *
 *  Sent again ([sendAgain]) each stays here, on disk too, until it ended: [begin], then [done] or [stays], under the
 *  target's lock of sending. Its number goes with it into the core's outbox, so Yo ending in between sends no second one. */
internal class UnsentYos(private val vault: Secrets) {
    private val yos = mutableMapOf<String, Int>()
    private val offline = mutableSetOf<String>()
    /** The number of the one that goes next, from its first try here on. */
    private val numbers = mutableMapOf<String, String>()
    /** A tap, and whose Yo it was (empty: kept by a build that did not note it). */
    private val taps = LinkedHashMap<String, String>()
    /** Being sent again for a tap: their bars do not ask for one. Not saved. */
    private val tried = mutableSetOf<String>()

    @Synchronized fun targets() = yos.keys.toList()
    @Synchronized fun count(target: String) = yos[target] ?: 0
    /** For a tap on the bar. */
    @Synchronized fun waits(target: String) = count(target) > 0 && target !in offline && target !in tried
    /** Those that go by themselves once there is a network. */
    @Synchronized fun offline() = offline.toList()
    /** Whose Yo that tap's was; null: it is none of these. */
    @Synchronized fun of(tap: String): String? = taps[tap]
    @Synchronized fun add(target: String, tap: String?, offline: Boolean = false) {
        if (!offline) this.offline -= target else if (target !in yos) this.offline += target
        yos[target] = count(target) + 1
        if (tap != null) { taps[tap] = target; if (taps.size > MOST_TAPS) taps.remove(taps.keys.first()) }
        save()
    }
    /** A tap's work run anew so late that its Yo is not sent blindly: kept for the bar's tap, unless it went ([went]: the
     *  core still has its number). False: it went, nothing is kept. */
    fun addUnlessGone(target: String, tap: String?, went: (String) -> Boolean): Boolean {
        if (tap != null && went(tap)) return false
        add(target, tap)
        return true
    }

    /** The number of the one that goes now. Null: none is left (another way sent it), or it waits for a tap and this is none. */
    @Synchronized fun begin(target: String, tapped: Boolean): String? {
        if (count(target) == 0 || !tapped && target !in offline) return null
        return numbers[target] ?: java.util.UUID.randomUUID().toString().also { numbers[target] = it; save() }
    }
    /** That one is over: the core has it, or it never goes. */
    @Synchronized fun done(target: String) {
        val left = count(target) - 1
        if (left < 0) return
        numbers.remove(target)
        if (left > 0) yos[target] = left else { yos.remove(target); offline -= target }
        save()
    }
    /** That one did not go. [offline]: it goes by itself; not where another failed meanwhile ([tapped]: all were tried). */
    @Synchronized fun stays(target: String, offline: Boolean, tapped: Boolean) {
        if (count(target) == 0) return
        if (!offline) this.offline -= target else if (tapped) this.offline += target
        save()
    }
    /** Those kept for [target] now go, one after the other, until one does not. [send]: with [begin] and its end. */
    suspend fun sendAgain(target: String, tapped: Boolean, send: suspend () -> Unit) {
        if (tapped) synchronized(this) { tried += target }
        try {
            repeat(count(target)) {
                val before = count(target)
                send()
                if (count(target) >= before) return
            }
        } finally { if (tapped) synchronized(this) { tried -= target } }
    }

    /** None go there any more. */
    @Synchronized fun drop(target: String) {
        offline -= target; numbers.remove(target)
        if (yos.remove(target) != null) save()
    }
    @Synchronized fun clear() { yos.clear(); offline.clear(); numbers.clear(); taps.clear(); tried.clear() }

    private fun save() {
        val kept = JSONObject(yos.toMap()).put(TAPS, JSONArray(taps.map { (tap, target) -> if (target.isEmpty()) tap else "$tap $target" }))
            .put(OFFLINE, JSONArray(offline.toList())).put(NUMBERS, JSONObject(numbers.toMap())).toString()
        try { vault.write(NAME, kept.toByteArray()) } catch (e: Exception) { android.util.Log.w("Yo", "unsent not saved: ${e::class.simpleName}") }
    }
    @Synchronized fun load() {
        val kept = vault.read(NAME)?.let { JSONObject(String(it)) } ?: return
        kept.keys().forEach { if (it != TAPS && it != OFFLINE && it != NUMBERS) yos[it] = kept.getInt(it) }
        kept.optJSONArray(OFFLINE)?.let { for (i in 0 until it.length()) offline += it.getString(i) }
        kept.optJSONObject(NUMBERS)?.let { of -> of.keys().forEach { numbers[it] = of.getString(it) } }
        kept.optJSONArray(TAPS)?.let {
            for (i in 0 until it.length()) it.getString(i).let { tap -> taps[tap.substringBefore(' ')] = tap.substringAfter(' ', "") }
        }
    }

    private companion object {
        const val NAME = "unsent-yos"
        /** No target: those are a user id, "group:" and a group's, or a name. */
        const val TAPS = "/taps"
        const val OFFLINE = "/offline"
        const val NUMBERS = "/numbers"
        const val MOST_TAPS = 50
    }
}
