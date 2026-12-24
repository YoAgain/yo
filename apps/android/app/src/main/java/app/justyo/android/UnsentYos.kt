package app.justyo.android

import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** The Yos that are not with the core, by target, each under a number of its own for as long as it exists: the core saves it
 *  with the Yo, so whatever ends in between, none goes twice ([YoSends]).
 *
 *  A target either waits ([offline]: it goes by itself) or asks ("Not Sent · Tap to Retry"). Only what is on disk waits:
 *  what could not be written is gone with the process, so its bar asks at once. And what this phone itself is in the way of
 *  (its clock, its storage full) waits a day, for a group three, then its bar asks too.
 *
 *  With the widget taps (their work's ids) whose Yo is one of them, in the same write: that work run anew leaves the Yo to
 *  this. */
internal class UnsentYos(private val vault: Secrets, private val reserve: Reserve? = null, private val clock: () -> Long = System::currentTimeMillis,
    private val log: (String) -> Unit = { android.util.Log.w("Yo", it) }) {
    /** Oldest first. */
    private val yos = mutableMapOf<String, List<String>>()
    private val offline = mutableSetOf<String>()
    /** A tap, and whose Yo it was (empty: kept by a build that did not note it). */
    private val taps = LinkedHashMap<String, String>()
    /** Being sent again for a tap: their bars do not ask for one. Not saved. */
    private val tried = mutableSetOf<String>()
    /** Since when this phone is in the way of what waits there. */
    private val phone = mutableMapOf<String, Long>()
    /** Those whose bars ask only as there was no room to keep them: they go by themselves once there is ([roomAgain]). */
    private val noRoom = mutableSetOf<String>()
    /** Those that wait and are on disk. */
    private var written = emptyMap<String, List<String>>()
    /** All that is on disk, and since when there is each of this process. */
    private var there = emptySet<String>()
    private val since = HashMap<String, Long>()
    /** The last write did not fit on the phone. */
    @Volatile var full = false
        private set

    @Synchronized fun targets() = yos.keys.toList()
    @Synchronized fun count(target: String) = yos[target]?.size ?: 0
    @Synchronized fun has(target: String, number: String) = number in yos[target].orEmpty()
    @Synchronized fun numbers() = yos.mapValues { it.value }
    /** For a tap on the bar. */
    @Synchronized fun waits(target: String) = count(target) > 0 && target !in offline && target !in tried
    /** Those that go by themselves once there is a network. */
    @Synchronized fun offline() = offline.toList()
    /** Whose Yo that tap's was; null: it is none of these. */
    @Synchronized fun of(tap: String): String? = taps[tap]
    /** Whether something waits for this phone itself. */
    @Synchronized fun phoneInTheWay() = phone.isNotEmpty()

    /** The Yo [number] is not with the core; one held already ([hold]) stays the one. [phone]: this phone is what is in the
     *  way. True: it waits, and goes by itself; not where another failed before. */
    @Synchronized fun add(target: String, number: String, tap: String?, offline: Boolean = false, phone: Boolean = false): Boolean {
        val before = yos[target].orEmpty()
        val held = number in before
        if (!offline) this.offline -= target else if (before.isEmpty() || target in noRoom) this.offline += target
        if (!held) { yos[target] = before + number; since[number] = clock() }
        note(target, tap)
        return waitsOn(target, phone)
    }
    /** Under way for a while: from here on it goes though Yo ends. False: not on disk, its bar asks until it went. */
    @Synchronized fun hold(target: String, number: String, tap: String?): Boolean {
        if (number in yos[target].orEmpty()) return target in offline
        if (target !in yos) offline += target
        yos[target] = yos[target].orEmpty() + number; since[number] = clock()
        note(target, tap)
        return waitsOn(target, target in phone)
    }
    private fun note(target: String, tap: String?) {
        if (tap != null) { taps[tap] = target; if (taps.size > MOST_TAPS) taps.remove(taps.keys.first()) }
    }
    /** Saved, and whether [target]'s wait. */
    private fun waitsOn(target: String, phone: Boolean): Boolean {
        noRoom -= target
        if (target in offline && !inTime(target, phone)) offline -= target
        if (target !in offline) this.phone -= target
        save()
        if (target in offline && !written[target].orEmpty().containsAll(yos[target].orEmpty())) {
            offline -= target; this.phone -= target
            if (full) noRoom += target
        }
        return target in offline
    }
    private fun inTime(target: String, phone: Boolean): Boolean {
        if (!phone) { this.phone -= target; return true }
        val now = clock()
        val since = this.phone[target]?.takeIf { it <= now } ?: now // set back meanwhile: from now on
        this.phone[target] = since
        return now - since < if (target.startsWith("group:")) GROUP_MS else FRIEND_MS
    }
    /** A tap's work run anew so late that its Yo is not sent blindly: kept for the bar's tap, unless it went ([went]: the
     *  core still has its number). False: it went, nothing is kept. */
    fun addUnlessGone(target: String, tap: String?, went: (String) -> Boolean): Boolean {
        if (tap != null && went(tap)) return false
        add(target, tap ?: UUID.randomUUID().toString(), tap)
        return true
    }

    /** The number of the one that goes now. Null: none is left (another way sent it), or it waits for a tap and this is none. */
    @Synchronized fun begin(target: String, tapped: Boolean): String? =
        if (!tapped && target !in offline) null else yos[target]?.firstOrNull()
    /** That one is over: the core has it, or it never goes. */
    @Synchronized fun done(target: String, number: String) {
        val before = yos[target] ?: return
        if (number !in before) return
        val left = before - number
        phone -= target
        if (left.isNotEmpty()) yos[target] = left else { yos.remove(target); offline -= target }
        save()
    }
    /** The disk has none any more that is over. To be asked before a new number is taken: the core forgets old ones then, and
     *  one read back after that would go a second time. False: it can not be written now, and one of them is that old. */
    @Synchronized fun settled(): Boolean {
        fun over() = there - yos.values.flatten().toSet()
        if (over().isNotEmpty()) save()
        return over().all { clock() - (since[it] ?: 0) in 0..KNOWN_MS }
    }
    /** There is room again: what only lacked it waits like any other, and goes by itself. */
    @Synchronized fun roomAgain() = noRoom.filter { count(it) > 0 }.forEach { offline += it; waitsOn(it, false) }
    /** That one did not go. [offline]: it goes by itself; not where another failed meanwhile ([tapped]: all were tried, and
     *  the time [phone] may take begins anew). As [add]. */
    @Synchronized fun stays(target: String, offline: Boolean, tapped: Boolean, phone: Boolean = false): Boolean {
        if (count(target) == 0) return offline
        if (tapped) this.phone -= target
        if (!offline) this.offline -= target else if (tapped) this.offline += target
        return waitsOn(target, phone)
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

    /** A friend known by the name only is known by the user now. */
    @Synchronized fun moved(from: String, to: String) {
        val more = yos.remove(from) ?: return
        val asks = from !in offline || yos[to] != null && to !in offline
        offline -= from; phone.remove(from)?.let { phone[to] = minOf(it, phone[to] ?: it) }
        yos[to] = more + yos[to].orEmpty()
        if (asks) { offline -= to; phone -= to } else offline += to
        taps.entries.forEach { if (it.value == from) it.setValue(to) }
        save()
    }
    /** None go there any more. */
    @Synchronized fun drop(target: String) {
        offline -= target; phone -= target
        if (yos.remove(target) != null) save()
    }
    /** Signed out: off the disk at once, whatever else the sign-out still has to do. */
    @Synchronized fun clear() {
        yos.clear(); offline.clear(); taps.clear(); tried.clear(); phone.clear(); noRoom.clear(); written = emptyMap()
        try { vault.delete(NAME); there = emptySet() } catch (e: Exception) { log("unsent not deleted: ${e::class.simpleName}") }
    }

    /** Before the phone is full. */
    @Synchronized fun keepRoom() { reserve?.fill() }

    private fun save() {
        val kept = JSONObject(yos.mapValues { it.value.size })
            .put(TAPS, JSONArray(taps.map { (tap, target) -> if (target.isEmpty()) tap else "$tap $target" }))
            .put(OFFLINE, JSONArray(offline.toList())).put(NUMBERS, JSONObject(yos.mapValues { JSONArray(it.value) }))
            .put(PHONE, JSONObject(phone.toMap())).toString()
        try {
            reserve.write { vault.write(NAME, kept.toByteArray()) }
            full = false; written = offline.associateWith { yos[it].orEmpty() }; there = yos.values.flatten().toSet(); since.keys.retainAll(there)
        } catch (e: Exception) {
            full = StorageFullGate.isFull(e)
            log("unsent not saved: ${e::class.simpleName}")
        }
    }
    @Synchronized fun load() {
        val kept = vault.read(NAME)?.let { JSONObject(String(it)) } ?: return
        val numbers = kept.optJSONObject(NUMBERS)
        for (target in kept.keys()) {
            if (target.startsWith("/")) continue
            // Builds before kept the number of the first one only, or none.
            val had = numbers?.optJSONArray(target)?.strings() ?: listOfNotNull(numbers?.optString(target)?.ifEmpty { null })
            yos[target] = had + List((kept.getInt(target) - had.size).coerceAtLeast(0)) { UUID.randomUUID().toString() }
        }
        offline += kept.optJSONArray(OFFLINE)?.strings().orEmpty().filter { it in yos }
        kept.optJSONObject(PHONE)?.let { of -> of.keys().forEach { if (it in offline) phone[it] = of.getLong(it) } }
        kept.optJSONArray(TAPS)?.strings()?.forEach { taps[it.substringBefore(' ')] = it.substringAfter(' ', "") }
        there = yos.values.flatten().toSet()
        // The numbers made here are on disk before one goes.
        save()
    }
    private fun JSONArray.strings() = List(length()) { getString(it) }

    private companion object {
        const val NAME = "unsent-yos"
        /** No target: those are a user id, "group:" and a group's, or a name. */
        const val TAPS = "/taps"
        const val OFFLINE = "/offline"
        const val NUMBERS = "/numbers"
        const val PHONE = "/phone"
        const val MOST_TAPS = 50
        /** As long as the core lets a Yo wait for a friend's new key, and one for a group's member (spec 3.3, 3.4). */
        const val FRIEND_MS = 24 * 3_600_000L
        const val GROUP_MS = 3 * FRIEND_MS
        /** The core knows a number for an hour at least. */
        const val KNOWN_MS = 50 * 60_000L
    }
}
