package app.justyo.android

import org.json.JSONArray
import org.json.JSONObject

/** Which own Yos the notification "Yo Not Sent Yet" told of already: one, silent, 15 minutes after Yo was left with something
 *  unsent. Never twice for the same Yo, so it is on disk before it is told; in doubt it is not told. */
internal class UnsentNote(private val vault: Secrets) {
    /** What is unsent now. [ids]: the Yos, photos and videos kept here. [core]: something waits in the core's outbox, which
     *  has no names for it. [unsure]: something of it is on its way right now, so nobody knows yet: look again. */
    data class Waiting(val ids: Set<String>, val core: Boolean, val unsure: Boolean = false) { val none get() = ids.isEmpty() && !core && !unsure }

    private fun told(): Waiting = vault.read(NAME)?.let { JSONObject(String(it)) }?.let { kept ->
        val ids = kept.getJSONArray("ids")
        Waiting(List(ids.length()) { ids.getString(it) }.toSet(), kept.getBoolean("core"))
    } ?: Waiting(emptySet(), false)
    private fun keep(told: Waiting) =
        if (told.none) vault.delete(NAME) else vault.write(NAME, JSONObject().put("ids", JSONArray(told.ids.toList())).put("core", told.core).toString().toByteArray())

    /** One told of that is here no more went, or went on to the core: what waits there counts as told until nothing does. */
    private fun still(told: Waiting, now: Waiting) = Waiting(told.ids intersect now.ids, now.core && (told.core || !now.ids.containsAll(told.ids)))
    /** A look at what is unsent: what went is forgotten. */
    @Synchronized fun look(now: Waiting) { if (now.unsure) return; val told = told(); val left = still(told, now); if (left != told) keep(left) }
    /** Whether to tell of it: something is in it that was never told of. Noted already then. Throws: not noted, not to be told. */
    @Synchronized fun tell(now: Waiting): Boolean {
        if (now.unsure) return false
        val told = still(told(), now)
        if (told.ids.containsAll(now.ids) && (told.core || !now.core)) return false
        keep(now)
        return true
    }

    companion object {
        private const val NAME = "unsent-told"
        const val AFTER_MS = 15 * 60_000L
    }
}
