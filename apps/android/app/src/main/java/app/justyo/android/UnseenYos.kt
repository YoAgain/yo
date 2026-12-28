package app.justyo.android

import org.json.JSONObject
import uniffi.yo.ListKind

/** A Yo on `target`'s bar (`Friend.target`), sent by `user` at `at`; `name`: the sender's, for a member not on the list.
 *  `more`: how many earlier ones of theirs there it counts for too, of very many (`UnseenYos`). */
internal data class UnseenYo(val id: String, val target: String, val user: String, val at: Long, val kind: ListKind, val name: String?,
                             val more: Int = 0) {
    fun json(): JSONObject = JSONObject().put("id", id).put("target", target).put("user", user).put("at", at)
        .put("kind", kind.name).put("name", name).put("more", more.takeIf { it > 0 })
    companion object {
        fun from(j: JSONObject) = UnseenYo(j.getString("id"), j.getString("target"), j.getString("user"), j.getLong("at"),
            ListKind.entries.firstOrNull { it.name == j.optString("kind") } ?: ListKind.YO, j.stringOrNull("name"), j.optInt("more"))
    }
}

/** Which Yos this process has taken in, each once (#54). One `kept` by the process before (`UnseenYos`) is on its bar, but
 *  that process may have ended before it was notified: handed over again by the core, it is still to be. */
internal class TakenIn {
    private val ids = LinkedHashSet<String>()
    private val kept = HashSet<String>()
    /** The newest that are on their bar and in the count, short: saved with the count. What the core could not save (the
     *  phone's storage full) comes from the hub again after a restart, and was counted twice then (2UHdwJrcvx). */
    private val counted = LinkedHashSet<String>()
    private val before = HashSet<String>()

    @Synchronized fun first(id: String): Boolean = new(id) && mark(id) !in before
    private fun new(id: String): Boolean {
        if (!ids.add(id)) return false
        if (ids.size > 2000) ids.remove(ids.first())
        return true
    }
    /** It is on its bar and in the count now, not sooner: saved before that, it would be in neither. */
    @Synchronized fun counted(id: String) { counted += mark(id); if (counted.size > MOST) counted.remove(counted.first()) }
    @Synchronized fun marks(): List<String> = counted.toList()
    @Synchronized fun restore(marks: List<String>) { before += marks; counted += marks }
    private fun mark(id: String) = java.security.MessageDigest.getInstance("SHA-256").digest(id.toByteArray())
        .take(8).joinToString("") { "%02x".format(it) }
    @Synchronized fun kept(id: String): Boolean = new(id).also { if (it) kept += id }
    /** Once: `YoShade` knows the ones notified. */
    @Synchronized fun handedAgain(id: String): Boolean = kept.remove(id)
    @Synchronized fun clear() { ids.clear(); kept.clear(); counted.clear(); before.clear() }

    private companion object { const val MOST = 500 }
}

/**
 * The Yos nobody saw yet (#54). The list's bars live in the process alone: Android ends it in the background, or it dies
 * as it opens, and the core no longer has what it handed over. Kept with the list (`Repository.persist`, before the
 * core forgets them) and put on the bars again at the next start, until their bar was on screen for a second at a
 * stretch (the core's `YO_SEEN_MS`), they were answered, or another device of the account showed them (#34). The one
 * measure of "seen": the notification goes, and the account's other devices are told, with it (`Repository.done`).
 */
internal class UnseenYos {
    /** `changed`: some were seen now (to be saved); `done`: the bars whose last ones they were; `next`: when the ones on
     *  screen will be. */
    data class Look(val changed: Boolean, val done: Set<String>, val next: Long?)

    private val yos = LinkedHashMap<String, UnseenYo>()
    private val since = HashMap<String, Long>()

    @Synchronized fun add(yo: UnseenYo) {
        yos.putIfAbsent(yo.id, yo)
        if (yos.size > MOST) makeRoom()
    }
    /** Who sent the most to one bar gives the room: their two oldest there become one that counts for both. So nobody's
     *  Yo goes because others sent many. With one of each sender a group's oldest goes; the newest of a bar always stays. */
    private fun makeRoom() {
        val most = yos.values.groupBy { it.target to it.user }.values.maxBy { it.size }
        val gone = if (most.size > 1) {
            val (old, next) = most
            yos[next.id] = next.copy(more = (next.more + old.more + 1).coerceAtMost(COUNTED))
            old.id
        } else {
            val newest = yos.values.associate { it.target to it.id }.values.toSet()
            yos.keys.firstOrNull { it !in newest } ?: return
        }
        forget { it.id == gone }
    }
    @Synchronized fun restore(kept: List<UnseenYo>) = kept.forEach(::add)
    @Synchronized fun all(): List<UnseenYo> = yos.values.toList()
    /** The bars with a Yo nobody saw. */
    @Synchronized fun targets(): Set<String> = yos.values.map { it.target }.toSet()
    /** Those with no bar on [friends] any more (a group left or removed from, a contact gone) or a blocked one: nobody
     *  waits to see their Yos. */
    fun withoutBar(friends: List<Friend>): Set<String> = targets() - friends.filter { !it.blocked }.map { it.target }.toSet()
    @Synchronized fun isEmpty() = yos.isEmpty()
    @Synchronized fun clear() { yos.clear(); since.clear() }

    /** `targets`: the bars on screen now, Yo in front. */
    @Synchronized fun onScreen(now: Long, targets: Set<String>): Look {
        since.keys.retainAll { yos[it]?.target in targets }
        yos.values.forEach { if (it.target in targets) since.putIfAbsent(it.id, now) }
        val before = targets()
        val changed = forget { yo -> since[yo.id]?.let { now - it >= SEEN_MS } == true }
        return Look(changed, before - targets(), since.values.minOrNull()?.plus(SEEN_MS))
    }

    /** `target`'s Yos sent up to `through` were seen otherwise: on another device, or answered, or their photo opened. */
    @Synchronized fun seen(target: String, through: Long = Long.MAX_VALUE) = forget { it.target == target && it.at <= through }

    private fun forget(gone: (UnseenYo) -> Boolean): Boolean {
        val ids = yos.values.filter(gone).map { it.id }.toSet()
        since.keys.removeAll(ids)
        return yos.keys.removeAll(ids)
    }

    companion object {
        const val SEEN_MS = 1_000L
        /** Kept one by one; more only where more bars than that have one. */
        private const val MOST = 500
        /** The most one counts for: each is put on its bar again at the start. */
        const val COUNTED = 10_000
    }
}
