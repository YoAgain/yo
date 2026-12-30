package app.justyo.android

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import androidx.core.content.edit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID

// A stuck "Offline" as a problem report (StuckOffline), as iOS sends it (OfflineTrail.swift, StuckOffline.swift): the
// app's last events on its way to the hub, saved while the banner stays, sent once an episode is long or the app was
// ended in it. Facts of the code only: routes without ids, statuses, error classes, durations; never content or ids.

/** The app's trail of its way to the hub (set by `Repository`, [StuckOffline]): routes without ids, statuses and
 *  error classes only. */
object HubTrail {
    @Volatile var note: ((String) -> Unit)? = null
    /** A request starts (method, path: kept as the route without ids, kind): its token for [ended]. */
    @Volatile var started: ((String, String, String) -> Int)? = null
    @Volatile var ended: ((Int, String) -> Unit)? = null
}

/** The last [capacity] events, and the hub requests under way (a stuck one never ends, so never shows as an event). */
class OfflineTrail(private val capacity: Int = 30, private val clock: () -> Long = System::currentTimeMillis) {
    data class Entry(val at: Long, val text: String)

    private val entries = ArrayDeque<Entry>()
    private val running = HashMap<Int, Entry>()
    private var next = 0

    @Synchronized fun note(text: String) {
        entries.addLast(Entry(clock(), clean(text)))
        while (entries.size > capacity) entries.removeFirst()
    }

    /** A request starts: its token for [ended]. */
    @Synchronized fun started(text: String): Int {
        next += 1
        running[next] = Entry(clock(), clean(text))
        return next
    }

    /** A request ended: one event with how long it took and how it ended. */
    @Synchronized fun ended(token: Int, outcome: String) {
        val request = running.remove(token) ?: return
        note("${request.text} → $outcome ${"%.1f".format(Locale.ROOT, (clock() - request.at) / 1000.0)} s")
    }

    @Synchronized fun entries(): List<Entry> = entries.toList()

    /** The requests under way, longest first, as events of their start ("…": still waiting); the oldest 10 at most. */
    @Synchronized fun running(): List<Entry> = running.values.sortedBy { it.at }.take(10).map { Entry(it.at, it.text + " …") }

    companion object {
        /** One line, short; never a separator of the report's text or the saved form. */
        fun clean(text: String): String = text.map { if (it == '\n' || it == '\r' || it == '\t') ' ' else it }
            .joinToString("").take(120)

        /** A hub route as the trail keeps it: the method and the first two parts of the path, the inbox's wait; never
         *  what follows (a blob's, user's or group's id) nor another query. */
        fun route(method: String, path: String): String {
            val parts = path.split('?', limit = 2)
            val base = parts[0].split('/').filter { it.isNotEmpty() }.take(2).joinToString("/")
            var route = "$method $base"
            if (base == "v1/inbox" && parts.size == 2) {
                parts[1].split('&').firstOrNull { it.startsWith("wait=") }
                    ?.let { route += " wait=" + it.drop(5).takeWhile { c -> c in '0'..'9' }.take(4) }
            }
            return route
        }
    }
}

/** One "Offline" episode: when it began, how long it was on the screen, whether it was reported while running. */
data class OfflineEpisode(
    val since: Long,
    var shown: Double = 0.0,
    var reported: Boolean = false,
    var opened: String = "",
    var network: String = "",
    var flags: String = "",
    var trail: List<OfflineTrail.Entry> = emptyList(),
    /** The requests under way when last saved: a stuck one never ends, so never shows in [trail]. */
    var running: List<OfflineTrail.Entry> = emptyList(),
) {
    enum class Action { SAVE, REPORT }

    /** [elapsed] more seconds with "Offline" on the screen: saved past 15 s (each tick while it stays), reported
     *  once past 30 s. One tick counts [TICK_MOST] at most (one that spans a suspension no more than its own time). */
    fun tick(elapsed: Double): List<Action> {
        shown += elapsed.coerceIn(0.0, TICK_MOST)
        val actions = mutableListOf<Action>()
        if (shown >= SAVE_AFTER) actions += Action.SAVE
        if (shown >= REPORT_AFTER && !reported) { reported = true; actions += Action.REPORT }
        return actions
    }

    /** Found saved at launch: the app ended (force-stopped or killed) during an episode long enough to matter. */
    val worthReportingAfterRelaunch: Boolean get() = shown >= SAVE_AFTER

    /** The report's text: the facts on one line, then the trail, newest last, each with its age at [now]. */
    fun details(kind: String, now: Long, running: List<OfflineTrail.Entry> = emptyList()): String {
        val stamp = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.ROOT).apply { timeZone = TimeZone.getTimeZone("UTC") }
        val lines = mutableListOf("$kind: Offline ${shown.toInt()} s on screen since ${stamp.format(Date(since))} · opened: " +
            opened.ifEmpty { "?" } + " · network: " + network.ifEmpty { "?" } + (if (flags.isEmpty()) "" else " · $flags"))
        fun line(entry: OfflineTrail.Entry) = "%7.1f s ".format(Locale.ROOT, (entry.at - now) / 1000.0) + entry.text
        trail.forEach { lines += line(it) }
        if (running.isNotEmpty()) { lines += "under way:"; running.forEach { lines += line(it) } }
        return lines.joinToString("\n")
    }

    /** Saved form: the fields, then the trail and the requests under way, a line each ("at\ttext", "!" before a request;
     *  texts never hold a tab or line break). */
    fun encode(): String = (listOf("$since", "$shown", "$reported", opened, network, flags).map(OfflineTrail::clean) +
        trail.map { "${it.at}\t${it.text}" } + running.map { "!${it.at}\t${it.text}" }).joinToString("\n")

    companion object {
        const val SAVE_AFTER = 15.0
        const val REPORT_AFTER = 30.0
        const val TICK_MOST = 6.0

        fun decode(text: String): OfflineEpisode? = runCatching {
            val lines = text.split('\n')
            fun entry(line: String) = line.removePrefix("!").split('\t', limit = 2).let { (at, text) -> OfflineTrail.Entry(at.toLong(), text) }
            val rest = lines.drop(6)
            OfflineEpisode(lines[0].toLong(), lines[1].toDouble(), lines[2].toBooleanStrict(), lines[3], lines[4], lines[5],
                rest.filter { !it.startsWith("!") }.map(::entry), rest.filter { it.startsWith("!") }.map(::entry))
        }.getOrNull()
    }
}

/** At most [PER_DAY] reports in any 24 hours. */
object OfflineReportLimit {
    const val PER_DAY = 3

    /** Whether one may go now; [sent] keeps only the last 24 hours (with this one added when allowed). */
    fun allow(sent: MutableList<Long>, now: Long): Boolean {
        sent.removeAll { now - it >= 86_400_000L || it > now }
        if (sent.size >= PER_DAY) return false
        sent += now
        return true
    }
}

/** The app's side: episodes of the banner's "Offline", saved and reported through [CrashReports]. */
class StuckOffline(context: Context, private val crashes: CrashReports, private val scope: CoroutineScope) {
    val trail = OfflineTrail()
    private val preferences = context.applicationContext.getSharedPreferences("stuckOffline", Context.MODE_PRIVATE)
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val startedAt = System.currentTimeMillis()
    @Volatile private var foreground = false
    @Volatile private var offlineNow = false
    private var episode: OfflineEpisode? = null
    private var ticking: Job? = null
    private var lastReturn = 0L
    private var lastTap = 0L
    private var returns = 0
    /** Whether the state or the hub is why (the banner's `Connection`). */
    var flags: () -> String = { "" }

    /** Made at launch (`Repository`): an episode the last run left saved (ended in it: force-stopped or killed), read
     *  before anything in front can forget it. */
    init {
        trail.note("launch")
        preferences.getString("episode", null)?.let { saved ->
            preferences.edit(commit = true) { remove("episode") }
            OfflineEpisode.decode(saved)?.takeIf { it.worthReportingAfterRelaunch }?.let { report(it, "relaunched", it.running) }
        }
    }

    @Synchronized fun tapped() { lastTap = System.currentTimeMillis(); trail.note("notification tapped") }

    /** Yo in front or gone from it (`Repository.active`): back in front, an episode left before ended there. */
    @Synchronized fun active(on: Boolean) {
        trail.note(if (on) "foreground" else "background")
        foreground = on
        if (!on) return
        lastReturn = System.currentTimeMillis()
        returns += 1
        forget()
        if (offlineNow) episode = OfflineEpisode(System.currentTimeMillis())
    }

    private fun forget() { episode = null; preferences.edit { remove("episode") } }

    /** How Yo came to the front last: by a tapped notification (within 10 s) or otherwise. */
    private val opened: String get() {
        if (lastReturn == 0L) return "not yet in front"
        var how = if (lastTap != 0L && kotlin.math.abs(lastTap - lastReturn) < 10_000) "notification tap" else "icon or other"
        if (returns == 1 && lastReturn - startedAt > 3_000) how += " (started in the background before)"
        return how
    }

    private val network: String get() = runCatching {
        val caps = connectivity.getNetworkCapabilities(connectivity.activeNetwork) ?: return@runCatching "none"
        when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "wired"
            else -> "other"
        }
    }.getOrDefault("unknown")

    /** The banner's "Offline" shown or gone. */
    @Synchronized fun offline(on: Boolean) {
        if (on == offlineNow) return
        offlineNow = on
        trail.note(if (on) "Offline shown (${flags()})" else "Offline cleared")
        ticking?.cancel()
        ticking = null
        if (!on) { if (foreground) forget(); return }
        if (episode == null) episode = OfflineEpisode(System.currentTimeMillis())
        ticking = scope.launch {
            while (isActive) {
                delay(5_000)
                // Only time on the screen counts; away, the episode waits (a kill then is found at the next launch).
                if (foreground) tick(5.0)
            }
        }
    }

    @Synchronized private fun tick(elapsed: Double) {
        val current = episode ?: return
        val actions = current.tick(elapsed)
        current.opened = opened
        current.network = network
        current.flags = flags()
        current.trail = trail.entries()
        current.running = trail.running()
        if (OfflineEpisode.Action.SAVE in actions) preferences.edit { putString("episode", current.encode()) }
        if (OfflineEpisode.Action.REPORT in actions) report(current, "running", trail.running())
    }

    /** A sign-up given up without an answer ([SignUpLine]): [how] it went, and the way to the hub before. Without any
     *  network nothing is wrong. */
    @Synchronized fun signUp(how: String) {
        trail.note("gave up, $how")
        if (network == "none") return
        val now = System.currentTimeMillis()
        val episode = OfflineEpisode(now, opened = opened, network = network, trail = trail.entries())
        queue("SignUp", how.substringBefore(':'), "Onboarding", episode.details(how, now, trail.running()), now)
    }

    private fun report(episode: OfflineEpisode, kind: String, running: List<OfflineTrail.Entry>) =
        System.currentTimeMillis().let { queue("StuckOffline", kind, "Connection", episode.details(kind, it, running), it) }

    /** Into the crash reports' queue (sent as the Send Crashes choice says), at most 3 a day. Queued off this object's
     *  lock: the crash reports hold theirs over a request, whose answer comes back here (`Connection`). */
    private fun queue(domain: String, code: String, place: String, details: String, now: Long) {
        val sent = preferences.getString("sent", "").orEmpty().split(',').mapNotNull { it.toLongOrNull() }.toMutableList()
        if (!OfflineReportLimit.allow(sent, now)) return
        preferences.edit(commit = true) { putString("sent", sent.joinToString(",")) }
        val report = JSONObject()
            .put("uuid", UUID.randomUUID().toString()).put("app", BuildConfig.YO_APP).put("os", "Android ${Build.VERSION.SDK_INT}")
            .put("model", "Android").put("domain", domain).put("code", code).put("place", place)
            .put("details", details).toString()
        scope.launch(Dispatchers.IO) {
            crashes.queueError(report)
            try { crashes.flush() } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (_: Exception) {}
        }
    }

    companion object {
        /** Set on the notifications' intents: Yo opened by a tap on one. */
        const val OPENED_BY_NOTIFICATION = "yo_opened_by_notification"
    }
}
