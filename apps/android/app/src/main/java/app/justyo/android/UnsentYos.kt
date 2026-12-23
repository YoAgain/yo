package app.justyo.android

import org.json.JSONArray
import org.json.JSONObject

/** Yos that did not go, by target: the bar says "Not Sent · Tap to Retry" until a tap sent them. With the widget taps
 *  (their work's ids) whose Yo is one of them, in the same write: that work run anew leaves the Yo to the bar's tap. */
internal class UnsentYos(private val vault: Secrets) {
    private val yos = mutableMapOf<String, Int>()
    private val taps = ArrayDeque<String>()

    @Synchronized fun targets() = yos.keys.toList()
    @Synchronized fun waits(target: String) = (yos[target] ?: 0) > 0
    @Synchronized fun has(tap: String) = tap in taps
    @Synchronized fun add(target: String, tap: String?) {
        yos[target] = (yos[target] ?: 0) + 1
        if (tap != null) { taps += tap; if (taps.size > MOST_TAPS) taps.removeFirst() }
        save()
    }
    /** A tap's work run anew so late that its Yo is not sent blindly: kept for the bar's tap, unless it went ([went]: the
     *  core still has its number). False: it went, nothing is kept. */
    fun addUnlessGone(target: String, tap: String?, went: (String) -> Boolean): Boolean {
        if (tap != null && went(tap)) return false
        add(target, tap)
        return true
    }
    /** How many there were; null: none. */
    @Synchronized fun take(target: String): Int? = yos.remove(target)?.also { save() }
    @Synchronized fun clear() { yos.clear(); taps.clear() }

    private fun save() {
        val kept = JSONObject(yos.toMap()).put(TAPS, JSONArray(taps.toList())).toString()
        try { vault.write(NAME, kept.toByteArray()) } catch (e: Exception) { android.util.Log.w("Yo", "unsent not saved: ${e::class.simpleName}") }
    }
    @Synchronized fun load() {
        val kept = vault.read(NAME)?.let { JSONObject(String(it)) } ?: return
        kept.keys().forEach { if (it != TAPS) yos[it] = kept.getInt(it) }
        kept.optJSONArray(TAPS)?.let { for (i in 0 until it.length()) taps += it.getString(i) }
    }

    private companion object {
        const val NAME = "unsent-yos"
        /** No target: those are a user id, "group:" and a group's, or a name. */
        const val TAPS = "/taps"
        const val MOST_TAPS = 50
    }
}
