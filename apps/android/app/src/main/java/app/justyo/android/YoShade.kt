package app.justyo.android

import android.app.Notification
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import org.json.JSONObject
import uniffi.yo.ListKind

/** A Yo to be notified; `id` ends in when it was sent: "thread/user/sent at". */
internal class YoNews(val thread: String, val id: String, val kind: ListKind, val friend: Friend? = null, val name: String? = null,
                      val sender: String? = null, val color: Int? = null, val account: String? = null, val rank: Int = 0) {
    val at = System.currentTimeMillis()
}

/** A conversation in the shade: with a notification of its own (`up`), or named by the summary alone. */
internal class YoTalk(val thread: String, var request: Boolean) {
    /** The Yo it began with: a saved number is this notification's only if it began with the same one. */
    var first = ""
    val ids = LinkedHashSet<String>()
    /** How many of each `ListKind`; `added`: those of them not on its notification yet. */
    val kinds = IntArray(ListKind.entries.size)
    val added = IntArray(ListKind.entries.size)
    val count get() = kinds.sum()
    var line = ""
    /** When its newest Yo was sent. */
    var last = 0L
    var up = false
    var posted = 0L
    /** The newest Yo it was posted with: what Android has without it is one of before. */
    var with = ""
    /** Android was seen to have it since: not there any more means gone. */
    var stood = false
    /** The newest of `added`. */
    val news = ArrayDeque<YoNews>()
    var notification: Notification? = null

    fun add(yo: YoNews) {
        ids += yo.id
        if (ids.size > IDS) ids -= ids.first()
        kinds[yo.kind.ordinal]++; added[yo.kind.ordinal]++
        last = maxOf(last, YoShade.sentAt(yo.id))
        news += yo
        if (news.size > NEWS) news.removeFirst()
    }
    fun told() { news.clear(); added.fill(0) }

    private companion object {
        const val IDS = 500
        /** As many messages as Android keeps in one notification. */
        const val NEWS = NotificationCompat.MessagingStyle.MAXIMUM_RETAINED_MESSAGES
    }
}

/** What Android has: conversations, the `first` of each the summary names (null: none there), how many notifications of another kind. */
internal class Standing(val talks: List<YoTalk>, val summary: Set<String>?, val others: Int)

/** Android's side (`YoNotifications`; a model of it in the tests). */
internal interface Shade {
    fun standing(): Standing
    fun line(talk: YoTalk): String
    /** `talk` with its `news`. */
    fun post(talk: YoTalk, rings: Boolean)
    fun cancel(thread: String)
    /** Naming these conversations; none: taken away. */
    fun summary(talks: List<YoTalk>)
}

/**
 * Which Yos are notified when (#54). A conversation's first Yo at once, with a sound. What else comes while Yos keep
 * coming is gathered; once it is quiet each number is updated, once and silently, if its notification still stands.
 * One that does not (tapped, swiped away, read) is over: only a new Yo brings it back, counted from one.
 *
 * Android shows 50 notifications of an app and drops every later one without a word. So room is made first: friends
 * before strangers, the newest first, and the summary names the others.
 *
 * Not thread-safe, never waits: `step` says when it is to be called again (`YoNotifications`).
 */
internal class YoShade(private val shade: Shade, private val over: (Long) -> Boolean = { false }, private val now: () -> Long) {
    private val talks = LinkedHashMap<String, YoTalk>()
    /** To be posted with a sound as soon as Android has room; to be updated once it is quiet. */
    private val fresh = LinkedHashSet<YoTalk>()
    private val gathered = LinkedHashSet<YoTalk>()
    /** Taken away by Yo, when: Android has them for a moment longer. */
    private val left = HashMap<String, Long>()
    /** The summary's lines, and the `first` of each conversation in it. */
    private var summary: List<String>? = null
    private var named = emptySet<String>()
    private var summaryPosted = 0L
    private var summaryStood = false
    /** It says too little: updated with the gathered. */
    private var summaryDue = false
    /** Notified by the process before, also what is gone since. */
    private val told = HashSet<String>()
    private var lastCame = -QUIET_MS
    private var gatheredSince = 0L
    private var due = 0L
    private var updated = -PAUSE_MS

    /** Nothing more is to be posted: `step` only looks. */
    val settled get() = fresh.isEmpty() && gathered.isEmpty() && !summaryDue
    /** Some Yo is not notified yet, and `save` leaves it out: the core is to keep it. Not for long. */
    val waits get() = talks.values.any(::open)
    private fun open(talk: YoTalk) = talk in fresh || talk.up && !talk.stood && talk.news.isNotEmpty()

    /** Yos that came together in the session [of] (null: in none): nothing once that is [over], as its sign-out clears after
     *  its end (`clear`). `step` is to follow. */
    fun came(yos: List<YoNews>, of: Long? = null) {
        if (of != null && over(of)) return
        look()
        val known = talks.values.flatMapTo(HashSet(told)) { it.ids }
        val touched = LinkedHashSet<YoTalk>()
        for (yo in yos) {
            // Handed over once more after the process ended: notified already.
            if (!known.add(yo.id)) continue
            val talk = talks.getOrPut(yo.thread) { YoTalk(yo.thread, false).also { it.first = yo.id } }
            talk.request = yo.friend?.request == true
            talk.add(yo)
            touched += talk
        }
        if (touched.isEmpty()) return
        touched.forEach { it.line = shade.line(it) }
        fresh += touched.filter { !it.up }
        makeRoom()
        // Every Yo rings, a burst once: what is new does, else the first of these.
        var rings = fresh.isEmpty() && now() - lastCame >= QUIET_MS
        lastCame = now()
        for (talk in touched) if (talk.up) {
            if (rings) post(talk, rings = true) else gather(talk)
            rings = false
        }
        if (fresh.isEmpty()) summarizeSoon()
    }

    /** Posts what may go now. How long until the next call; null: nothing is left. */
    fun step(): Long? {
        val standing = look() // what does not stand any more is not updated
        if (fresh.isNotEmpty()) {
            // Android still counts those just taken away, and does not have those just posted. One it still has, taken
            // away a moment ago, would be an update of that one, and dropped among many.
            val there = standing.talks.mapTo(HashSet()) { it.thread }
            val room = ANDROID - 1 - standing.others - (there + talks.values.filter { it.up }.map { it.thread } +
                left.filterValues { now() - it < LOOK_MS }.keys).size
            val go = fresh.filter { it.thread !in there }.take(room.coerceAtLeast(0))
            go.forEach { post(it, rings = true) }
            // It sounded only now: the quiet begins anew.
            if (go.isNotEmpty()) lastCame = now()
            val more = fresh.isNotEmpty() && now() - lastCame < GONE_MS
            if (!more) { fresh.forEach { it.told() }; fresh.clear() }
            if (go.isNotEmpty() || !more) summarizeSoon()
            if (more) return ROOM_MS
        }
        // Not seen to stand yet: looked at once more soon, or it could be swiped away and nobody knew.
        val unsure = talks.values.any { it.up && !it.stood } || summary != null && !summaryStood
        fun within(ms: Long) = if (unsure) minOf(ms, LOOK_MS) else ms
        if (settled) return if (unsure) LOOK_MS else null
        maxOf(due, updated + PAUSE_MS).let { if (now() < it) return within(it - now()) }
        gathered.firstOrNull { it.stood }?.let { summaryDue = true; post(it, rings = false); return within(PAUSE_MS) }
        if (gathered.isNotEmpty()) return LOOK_MS
        summarize()
        return if (unsure || !summaryStood) LOOK_MS else null
    }

    /** Read here or on another device, or answered. Whether any was there. `step` is to follow. */
    fun seen(threads: Collection<String>): Boolean {
        look()
        val gone = threads.mapNotNull { talks.remove(it) }
        if (gone.isEmpty()) return false
        gone.forEach(::takeAway)
        if (talks.isEmpty()) summarize() else summarizeSoon()
        return true
    }
    /** Another device showed `thread` through the message sent at `through`: gone if it holds no later one. */
    fun seen(thread: String, through: Long): Boolean {
        look()
        return talks[thread]?.let { it.last <= through } == true && seen(listOf(thread))
    }
    fun threads(): Set<String> { look(); return talks.keys.toSet() }
    fun clear() { talks.clear(); fresh.clear(); gathered.clear(); left.clear(); told.clear(); summary = null; named = emptySet(); summaryDue = false }

    /** For the next process, without what the core hands over again (`waits`). */
    fun save(): JSONObject = JSONObject().put(CAME, lastCame).also { all ->
        for (talk in talks.values) {
            val open = open(talk)
            val kinds = if (open) talk.kinds.zip(talk.added, Int::minus) else talk.kinds.toList()
            if (kinds.sum() == 0) continue
            val ids = talk.ids.toList().dropLast(if (open) talk.added.sum() else 0).takeLast(SAVED_IDS)
            all.put(talk.thread, JSONObject().put("first", talk.first).put("line", talk.line).put("last", talk.last)
                .put("request", talk.request).put("up", talk.up).put("named", summary != null && talk.first in named)
                .put("kinds", JSONArray(kinds)).put("ids", JSONArray(ids.map { it.removePrefix("${talk.thread}/") })))
        }
    }
    /** At the start: what Android still has is brought up to the number saved, who was not named yet is. `step` is to follow. */
    fun restore(saved: JSONObject?) {
        val standing = look()
        // Of before the phone restarted: the clock began anew.
        saved?.optLong(CAME, -QUIET_MS)?.takeIf { it <= now() }?.let { lastCame = it }
        for (thread in saved?.keys()?.asSequence()?.toList().orEmpty()) {
            val one = saved?.optJSONObject(thread) ?: continue
            val kinds = one.optJSONArray("kinds")?.let { k -> IntArray(ListKind.entries.size) { k.optInt(it) } } ?: continue
            val ids = one.optJSONArray("ids")?.let { ids -> List(ids.length()) { "$thread/${ids.getString(it)}" } }.orEmpty()
            told += ids
            val old = talks[thread]
            // Gone meanwhile, with its own notification or with the summary that named it.
            if (old == null && (one.optBoolean("up") || one.optBoolean("named") && one.optString("first") !in standing.summary.orEmpty())) continue
            if (old != null && (old.first != one.optString("first") || kinds.sum() <= old.count)) continue
            val talk = old ?: YoTalk(thread, one.optBoolean("request")).also { it.first = one.optString("first"); talks[thread] = it }
            kinds.copyInto(talk.kinds)
            talk.ids += ids
            talk.line = one.optString("line"); talk.last = one.optLong("last")
            if (talk.up) gather(talk)
        }
        if (standing.summary != null || talks.values.any { !it.up }) summarizeSoon()
    }

    /** `talks` as Android has them now: over is what it had, or should have by now, and has not. */
    private fun look(): Standing {
        val standing = shade.standing()
        val there = standing.talks.associateBy { it.thread }
        for (talk in talks.values.filter { it.up }) {
            val shown = there[talk.thread]
            val late = now() - talk.posted >= GONE_MS
            if (shown == null && (talk.stood || late)) over(talk)
            else if (shown != null && (late || talk.with in shown.ids)) talk.stood = true
        }
        if (standing.summary != null && SUMMARY !in left) {
            summaryStood = true
            if (summary == null) { summary = emptyList(); named = standing.summary }
        } else if (standing.summary == null && summary != null && (summaryStood || now() - summaryPosted >= GONE_MS)) {
            // Whom it named went with it.
            summary = null
            talks.values.removeAll { !it.up && it !in fresh && it.first in named }
        }
        left.values.removeAll { now() - it >= GONE_MS }
        for (talk in standing.talks) if (talk.thread !in talks && talk.thread !in left) {
            talk.up = true; talk.stood = true
            talks[talk.thread] = talk
        }
        return standing
    }
    /** Gone, and what was gathered before with it. Never seen to stand, the Yos after it came once it was gone: new. */
    private fun over(talk: YoTalk) {
        talks -= talk.thread; gathered -= talk
        if (talk.stood || talk.news.isEmpty()) return
        val new = YoTalk(talk.thread, talk.request)
        new.ids += talk.ids.toList().takeLast(talk.added.sum())
        new.first = new.ids.first(); new.last = talk.last; new.news += talk.news
        talk.added.copyInto(new.kinds); talk.added.copyInto(new.added)
        new.line = shade.line(new)
        talks[new.thread] = new; fresh += new; lastCame = now()
    }

    private fun makeRoom() {
        val room = MOST - 1 - shade.standing().others
        val (strangers, friends) = talks.values.filter { it.up || it in fresh }.sortedByDescending { it.last }.partition { it.request }
        val kept = friends.take((room - minOf(STRANGERS, strangers.size)).coerceAtLeast(1))
        (friends.drop(kept.size) + strangers.drop((room - kept.size).coerceAtLeast(0))).forEach(::takeAway)
        // Android shows a few lines of the summary only: who is far down in it is let go.
        talks.values.filter { !it.up && it !in fresh }.sortedByDescending { it.last }.drop(NAMED).forEach { talks -= it.thread }
    }
    private fun takeAway(talk: YoTalk) {
        if (talk.up) { shade.cancel(talk.thread); left[talk.thread] = now() }
        talk.up = false; talk.stood = false; talk.notification = null; talk.told()
        fresh -= talk; gathered -= talk
    }
    /** Updated once nothing came for a moment; Yos that never pause wait no longer than `LONGEST_MS`. */
    private fun gather(talk: YoTalk) { later(); gathered += talk }
    private fun later() {
        if (gathered.isEmpty() && !summaryDue) gatheredSince = now()
        due = minOf(now() + QUIET_MS, gatheredSince + LONGEST_MS)
    }
    private fun post(talk: YoTalk, rings: Boolean) {
        shade.post(talk, rings)
        // Many new ones at once count for Android's mean too: an update right after them would be dropped.
        updated = maxOf(updated, now() + if (talk.up) 0 else NEW_MS)
        if (!talk.up) { talk.up = true; talk.stood = false; talk.posted = now(); talk.with = talk.ids.last() }
        talk.told(); left -= talk.thread; fresh -= talk; gathered -= talk
    }
    /** The first at once (it bundles them), an update as any other: Android would drop the last of many. So is one right after
     *  the last was taken away: Android may still have that. */
    private fun summarizeSoon() { if (summary == null && SUMMARY !in left) summarize() else { later(); summaryDue = true } }
    private fun summarize() {
        summaryDue = false
        val all = talks.values.filter { it !in fresh }
        val lines = all.map { it.line }
        // Taken away with one conversation left, Android would take that one with it.
        if (lines.ifEmpty { null } == summary || summary == null && all.size < 2 && all.all { it.up }) return
        if (summary == null) { summaryPosted = now(); summaryStood = false; left -= SUMMARY }
        if (lines.isEmpty()) left[SUMMARY] = now()
        summary = lines.ifEmpty { null }
        named = all.mapTo(HashSet()) { it.first }
        updated = maxOf(updated, now())
        shade.summary(all)
    }

    companion object {
        /** Android's limit; Yo's own leaves room for what Android has not taken away yet. */
        const val ANDROID = 50
        const val MOST = 40
        /** Places friends leave to strangers. */
        const val STRANGERS = 8
        const val QUIET_MS = 2_000L
        private const val LONGEST_MS = 10_000L
        /** Between two updates: Android drops them past five a second, and a busy phone takes them unevenly. */
        private const val PAUSE_MS = 500L
        /** Longer after a new one: many at once bring Android's mean down to nothing. */
        private const val NEW_MS = 200L
        private const val ROOM_MS = 20L
        private const val LOOK_MS = 100L
        /** Posted or taken away this long ago, Android has done it. */
        private const val GONE_MS = 2_000L
        /** Conversations in the summary without a notification of their own. */
        const val NAMED = 200
        /** Saved of a conversation: enough to know those the core hands over again. */
        private const val SAVED_IDS = 50
        private const val SUMMARY = ""
        private const val CAME = "came"

        fun sentAt(id: String): Long = id.substringAfterLast('/').toLongOrNull() ?: 0
    }
}
