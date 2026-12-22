package app.justyo.android

import android.app.Notification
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
    val kinds = ArrayList<ListKind>()
    var line = ""
    /** When its newest Yo was sent. */
    var last = 0L
    var up = false
    var posted = 0L
    /** Android was seen to have it since: not there any more means gone. */
    var stood = false
    /** Not on its notification yet. */
    val news = ArrayList<YoNews>()
    var notification: Notification? = null
}

/** What Android has: conversations, whether the summary is there, how many notifications of another kind. */
internal class Standing(val talks: List<YoTalk>, val summary: Boolean, val others: Int)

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
internal class YoShade(private val shade: Shade, private val now: () -> Long) {
    private val talks = LinkedHashMap<String, YoTalk>()
    /** To be posted with a sound as soon as Android has room; to be updated once it is quiet. */
    private val fresh = LinkedHashSet<YoTalk>()
    private val gathered = LinkedHashSet<YoTalk>()
    /** Taken away by Yo, when: Android has them for a moment longer. */
    private val left = HashMap<String, Long>()
    private var summary: List<String>? = null
    private var summaryPosted = 0L
    private var summaryStood = false
    /** It stands, and says too little: updated with the gathered. */
    private var summaryDue = false
    private var lastCame = -QUIET_MS
    private var gatheredSince = 0L
    private var due = 0L
    private var updated = -PAUSE_MS

    /** Yos that came together. `step` is to follow. */
    fun came(yos: List<YoNews>) {
        look()
        val known = talks.values.flatMapTo(HashSet()) { it.ids }
        val touched = LinkedHashSet<YoTalk>()
        for (yo in yos) {
            // Handed over once more after the process ended: notified already.
            if (!known.add(yo.id)) continue
            val talk = talks.getOrPut(yo.thread) { YoTalk(yo.thread, false).also { it.first = yo.id } }
            talk.request = yo.friend?.request == true
            talk.ids += yo.id
            if (talk.ids.size > IDS) talk.ids -= talk.ids.first()
            talk.kinds += yo.kind
            talk.last = maxOf(talk.last, sentAt(yo.id))
            talk.news += yo
            touched += talk
        }
        if (touched.isEmpty()) return
        touched.forEach { it.line = shade.line(it) }
        fresh += touched.filter { !it.up }
        // Every Yo rings, a burst once: what is new does, else the first of these.
        var rings = fresh.isEmpty() && now() - lastCame >= QUIET_MS
        lastCame = now()
        makeRoom()
        for (talk in touched) if (talk.up) {
            if (rings) post(talk, rings = true) else gather(talk)
            rings = false
        }
        if (fresh.isEmpty()) summarizeSoon()
    }

    /** Posts what may go now. How long until the next call; null: nothing is left. */
    fun step(): Long? {
        if (fresh.isNotEmpty()) {
            // Android still counts those just taken away, and does not have those just posted.
            val there = shade.standing().let { s -> (s.talks.map { it.thread } + talks.values.filter { it.up }.map { it.thread }).toSet().size + s.others }
            val go = fresh.take((ANDROID - 1 - there).coerceAtLeast(0))
            go.forEach { fresh -= it; post(it, rings = true) }
            if (fresh.isNotEmpty() && now() - lastCame < GONE_MS) { if (go.isNotEmpty()) summarizeSoon(); return ROOM_MS }
            fresh.forEach { it.news.clear() }; fresh.clear()
            summarizeSoon()
        }
        if (gathered.isEmpty() && !summaryDue) return null
        maxOf(due, updated + PAUSE_MS).let { if (now() < it) return it - now() }
        look() // what does not stand any more is not among them
        gathered.firstOrNull()?.let { summaryDue = true; updated = now(); post(it, rings = false); return PAUSE_MS }
        summarize()
        return null
    }

    /** Read here or on another device, or answered. `step` is to follow. */
    fun seen(threads: Collection<String>) {
        look()
        val gone = threads.mapNotNull { talks.remove(it) }
        if (gone.isEmpty()) return
        gone.forEach(::takeAway)
        if (talks.isEmpty()) summarize() else summarizeSoon()
    }
    /** Another device showed `thread` through the message sent at `through`: gone if it holds no later one. */
    fun seen(thread: String, through: Long) {
        look()
        if (talks[thread]?.let { it.last <= through } == true) seen(listOf(thread))
    }
    fun threads(): Set<String> { look(); return talks.keys.toSet() }
    fun clear() { talks.clear(); fresh.clear(); gathered.clear(); summary = null; summaryDue = false }

    /** For the next process. Out of date is no harm: what does not stand then is not taken (`restore`). */
    fun save(): JSONObject = JSONObject().also { all ->
        for (talk in talks.values) all.put(talk.thread, JSONObject().put("first", talk.first).put("line", talk.line).put("last", talk.last)
            .put("request", talk.request).put("up", talk.up).put("kinds", talk.kinds.joinToString("") { it.ordinal.toString() }))
    }
    /** At the start: a notification left at an older number is brought up to it. `step` is to follow. */
    fun restore(saved: JSONObject?) {
        val standing = look()
        for (thread in saved?.keys()?.asSequence()?.toList().orEmpty()) {
            val one = saved?.optJSONObject(thread) ?: continue
            val kinds = one.optString("kinds").map { ListKind.entries.getOrElse(it - '0') { ListKind.YO } }
            val old = talks[thread]
            if (old == null && (one.optBoolean("up") || !standing.summary)) continue
            if (old != null && (old.first != one.optString("first") || kinds.size <= old.kinds.size)) continue
            val talk = old ?: YoTalk(thread, one.optBoolean("request")).also { it.first = one.optString("first"); talks[thread] = it }
            talk.kinds.clear(); talk.kinds += kinds
            talk.line = one.optString("line"); talk.last = one.optLong("last")
            if (talk.up) gather(talk)
        }
    }

    /** `talks` as Android has them now: over is what it had, or should have by now, and has not. */
    private fun look(): Standing {
        val standing = shade.standing()
        val there = standing.talks.associateBy { it.thread }
        for (talk in talks.values.filter { it.up }) {
            if (talk.thread in there) talk.stood = true
            else if (talk.stood || now() - talk.posted >= GONE_MS) { talks -= talk.thread; gathered -= talk }
        }
        if (standing.summary) { summaryStood = true; if (summary == null) summary = emptyList() }
        else if (summary != null && (summaryStood || now() - summaryPosted >= GONE_MS)) {
            // Its names went with it.
            summary = null
            talks.values.removeAll { !it.up && it !in fresh }
        }
        left.values.removeAll { now() - it >= GONE_MS }
        for (talk in standing.talks) if (talk.thread !in talks && talk.thread !in left) {
            talk.up = true; talk.stood = true
            talks[talk.thread] = talk
        }
        return standing
    }

    private fun makeRoom() {
        val room = MOST - 1 - shade.standing().others
        val (strangers, friends) = talks.values.filter { it.up || it in fresh }.sortedByDescending { it.last }.partition { it.request }
        val kept = friends.take((room - minOf(STRANGERS, strangers.size)).coerceAtLeast(1))
        (friends.drop(kept.size) + strangers.drop((room - kept.size).coerceAtLeast(0))).forEach(::takeAway)
    }
    private fun takeAway(talk: YoTalk) {
        if (talk.up) { shade.cancel(talk.thread); left[talk.thread] = now() }
        talk.up = false; talk.stood = false; talk.notification = null; talk.news.clear()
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
        talk.news.clear(); talk.up = true; talk.posted = now()
        left -= talk.thread; gathered -= talk
    }
    /** The first at once (it bundles them), an update as any other: Android would drop the last of many. */
    private fun summarizeSoon() { if (summary == null) summarize() else { later(); summaryDue = true } }
    private fun summarize() {
        summaryDue = false
        val all = talks.values.filter { it !in fresh }
        val lines = all.map { it.line }
        // Taken away with one conversation left, Android would take that one with it.
        if (lines == summary.orEmpty() || summary == null && all.size < 2 && all.all { it.up }) return
        summary = lines.takeIf { it.isNotEmpty() }
        summaryPosted = now(); summaryStood = false
        updated = now()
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
        private const val ROOM_MS = 20L
        /** Posted or taken away this long ago, Android has done it. */
        private const val GONE_MS = 2_000L
        private const val IDS = 500

        fun sentAt(id: String): Long = id.substringAfterLast('/').toLongOrNull() ?: 0
    }
}
