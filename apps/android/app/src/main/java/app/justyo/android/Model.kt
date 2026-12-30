package app.justyo.android

import android.net.Uri
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

fun utf8Limit(text: String, bytes: Int): String {
    val out = StringBuilder()
    var used = 0
    text.codePoints().forEachOrdered { point ->
        val chars = String(Character.toChars(point))
        val size = chars.toByteArray().size
        if (used + size <= bytes) { out.append(chars); used += size } else used = bytes + 1
    }
    return out.toString()
}
/** yo://services/NAME/connect?code=CODE, from a service's connect page (justyo.co/p/services/NAME). */
data class ConnectRequest(val service: String, val code: String)
fun isServiceLink(uri: Uri) = uri.scheme?.lowercase() == "yo" && uri.host?.lowercase() == "services"
/**
 * On from Yo 1.1: a connect link asks, then sends the code. Which services there are is the hub's (a service's connect
 * page); off, a connect link is swallowed and nothing is asked or sent.
 */
const val SERVICES_CONNECT = true
fun connectRequest(uri: Uri): ConnectRequest? {
    if (!SERVICES_CONNECT) return null
    if (!isServiceLink(uri) || uri.pathSegments.size != 2 || uri.pathSegments[1] != "connect") return null
    val service = uri.pathSegments[0].takeIf { Regex("[A-Za-z0-9._]{1,32}").matches(it) } ?: return null
    val code = uri.getQueryParameter("code")?.takeIf { Regex("[A-Za-z0-9_-]{43}").matches(it) } ?: return null
    return ConnectRequest(service.uppercase(), code)
}
/**
 * The invited name in an install referrer (justyo.co/NAME's Play link: `&referrer=yo_invite%3DNAME`, so the referrer
 * is `yo_invite=NAME`, its value percent-encoded); null for any other referrer. The name is checked as a username by
 * the caller (`usernameValid`) and by the hub before anything is added.
 */
fun referrerInvite(referrer: String?): String? {
    val value = referrer?.split('&')?.firstNotNullOfOrNull { part ->
        part.split('=', limit = 2).takeIf { it.size == 2 && it[0] == "yo_invite" }?.get(1)
    } ?: return null
    val name = runCatching { java.net.URLDecoder.decode(value, "UTF-8") }.getOrNull()?.trim() ?: return null
    // A broken percent-encoding decodes to U+FFFD: no name.
    return name.takeIf { it.isNotEmpty() && it.length <= 64 && '/' !in it && '\uFFFD' !in it }
}

/**
 * The install referrer's invite, once per install: [read] asks Google Play (none in F-Droid's build); a final answer
 * marks it read for good, whatever it holds; a valid name in it goes to [invite]. A passing failure leaves it unread,
 * to be asked at the next start.
 */
class InstallReferrerOnce(private val isRead: () -> Boolean, private val markRead: () -> Unit) {
    fun run(read: ((String?, Boolean) -> Unit) -> Unit, valid: (String) -> Boolean, invite: (String) -> Unit) {
        if (isRead()) return
        read { referrer, final ->
            if (!final) return@read
            markRead()
            referrerInvite(referrer)?.takeIf(valid)?.let(invite)
        }
    }
}

/** justyo.co's own one-part pages, never an invite (App Links take every one-part path; iOS has the same list). */
val SITE_PAGES = setOf("privacy", "security", "terms", "legal", "faq", "support", "services", "cli")

/** A site page that opened Yo (justyo.co/privacy): the same page under /p/, for the browser. The site's link rules
 *  leave its pages to the browser only on Android 15 with Google; elsewhere the manifest's one-part pattern takes every
 *  page too. /p/NAME is two parts, which the app never takes, so opening it cannot come back here. */
fun sitePageLink(host: String?, path: String?, fragment: String?): String? {
    if (host?.lowercase() !in setOf("justyo.co", "www.justyo.co")) return null
    val page = path?.trim('/')?.lowercase()?.takeIf { it in SITE_PAGES } ?: return null
    return "https://justyo.co/p/$page" + (fragment?.takeIf { it.isNotEmpty() }?.let { "#$it" } ?: "")
}

/** A code's mark of its account key (Oy spec 2.3), as the own code has it after the name: `#k=` and 22 characters. */
private val CodeMark = Regex("k=([A-Za-z0-9_-]{22})")
/** An invite as kept and handed on: the name, and the mark of its code if it has one ("Anna#k=…"; no name has a "#"). */
fun inviteOf(name: String, fragment: String?) = if (fragment != null && CodeMark.matches(fragment)) "$name#$fragment" else name
fun inviteOf(uri: Uri): String? = inviteName(uri)?.let { inviteOf(it, uri.fragment) }
fun invitedName(invite: String) = invite.substringBefore('#')
fun invitedMark(invite: String): String? = CodeMark.matchEntire(invite.substringAfter('#', ""))?.groupValues?.get(1)

fun inviteName(uri: Uri): String? {
    if (isServiceLink(uri)) return null
    val raw = when (uri.scheme?.lowercase()) {
        "yo" -> uri.encodedAuthority?.let(Uri::decode)  // yo://NAME, the website's "Open in Yo"
        "https", "http" -> uri.pathSegments.firstOrNull()?.takeIf { uri.host?.lowercase() in setOf("justyo.co", "www.justyo.co") }
        else -> null
    }
    // yo://camera and yo://open are Yo's own (iOS's intents), not names.
    if (uri.scheme?.lowercase() == "yo" && raw?.lowercase() in setOf("camera", "open")) return null
    return raw?.takeIf { it.isNotBlank() && it.lowercase() !in SITE_PAGES }
}
/** Yo codes the camera sees: each asks once, as an opened invite link does (iOS CodeSightings). A code stays answered
 *  while it is in view, also after its dialog was closed; out of view for [AwayMs] (or the camera closed), it may ask
 *  again. [sighted] with `canAsk` false (a dialog up, a video recording) asks nothing; a new code waits for the next. */
class CodeSightings {
    private val asked = HashMap<String, Long>()
    fun sighted(names: List<String>, now: Long, canAsk: Boolean): String? {
        asked.entries.removeAll { now - it.value >= AwayMs }
        var ask: String? = null
        for (name in names) {
            val key = name.lowercase()
            if (key in asked) asked[key] = now
            else if (canAsk && ask == null) { asked[key] = now; ask = name }
        }
        return ask
    }
    fun reset() = asked.clear()
    companion object { const val AwayMs = 3000L }
}
data class Friend(
    val key: String = UUID.randomUUID().toString(), val name: String, val color: Int,
    val user: String? = null, val group: String? = null, val blocked: Boolean = false,
    val gone: Boolean = false, val request: Boolean = false, val keyChanged: Boolean = false,
    val undo: Boolean = false, val undoSeconds: Int = 2, val bot: Boolean = false,
    /** A group with nobody else in it: it is deleted, not left. As the core has it, not stored. */
    val alone: Boolean = false,
) {
    /** The name as shown: a group's with its "#", a bot's with its "/" (the core's rule). */
    val title get() = uniffi.yo.listBarTitle(name, group != null, bot)
    val target get() = group?.let { "group:$it" } ?: user ?: name
    fun json() = JSONObject().put("key", key).put("name", name).put("color", color)
        .put("user", user).put("group", group).put("blocked", blocked).put("gone", gone)
        .put("request", request).put("keyChanged", keyChanged).put("undo", undo).put("undoSeconds", undoSeconds).put("bot", bot)
    companion object {
        fun from(j: JSONObject) = Friend(j.getString("key"), j.getString("name"), j.getInt("color"),
            j.stringOrNull("user"), j.stringOrNull("group"), j.optBoolean("blocked"), j.optBoolean("gone"),
            j.optBoolean("request"), j.optBoolean("keyChanged"), j.optBoolean("undo"), j.optInt("undoSeconds", 2), j.optBoolean("bot"))
    }
}
fun JSONObject.stringOrNull(key: String) = if (isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }
fun JSONArray.objects() = (0 until length()).map { getJSONObject(it) }
data class Received(val id: String, val target: String, val sender: String, val media: uniffi.yo.YoMedia,
    val video: Boolean, val duration: Int, val at: Long, val ready: Boolean = false, val consumed: Boolean = false)
data class AppState(
    val byFriend: Map<String,Long> = emptyMap(), val lastSent: Map<String,Long> = emptyMap(),val lastReceived: Map<String,Long> = emptyMap(),
    val listRows: Map<String, uniffi.yo.ListRow> = emptyMap(), val lockedRow: String? = null,
    val loading: Boolean = true, val username: String? = null, val friends: List<Friend> = emptyList(),
    val busy: Boolean = false, val error: String? = null, val update: Boolean = false,
    val broken: Boolean = false, val brokenBy: String? = null, val secured: Boolean = false, val recovery: String? = null,
    /** iOS `wordsSaved`: false after "Turn Off Recovery Key" until the new key is saved; `recoveryPasskey`: the passkey
     *  still opens the backup then (no red dot, `needsWayBack`). */
    val recoverySaved: Boolean = true, val recoveryPasskey: Boolean = false,
    /** With the vault: its note that the person has the recovery key (`showing`). */
    val recoveryConfirmed: Boolean = false,
    /** Whether this device holds the account's vault (Oy spec 2.6). */
    val hasVault: Boolean = false,
    /** `updating`: an old install signs in again ("Yo is updating…"). `googleBackup`: wanted in Google's cloud;
     *  `backedUp`: it is there, end-to-end encrypted. */
    val updating: Boolean = false,
    /** An unfinished registration waits for the hub (no network, or it is busy): why, for the page. */
    val waiting: String? = null,
    val googleBackup: Boolean = !BuildConfig.FLOSS, val backedUp: Boolean = !BuildConfig.FLOSS,
    /** Whether Google's cloud copy is there and opens the account (`ownCopyOpens`; F-Droid: never); null: not known yet
     *  (just started, or signing in), and nothing is said of it. */
    val cloudOpens: Boolean? = null,
    /** A passkey of before the vault that is no door of it: it still opens the backup of before, as long as that is there. */
    val passkeyBefore: Boolean = false,
    /** Why it is not there: no screen lock, or Google's device backup is off (Block Store's cloud copy rides on it). */
    val backupMissingReason: CloudMissing? = null,
    val media: List<Received> = emptyList(),
    val leftHanded: Boolean = false, val requestsOpen: Boolean = true,
    val sent: Long = 0, val received: Long = 0, val pendingInvite: String? = null,
    val keepConnection: Boolean = false,
    val lastSync: Long? = null, val firstYo: Boolean = false, val notice: String? = null, val appIcon: String? = null,
    /** The account is there, but this phone's storage is in the way of opening it ([waiting] says so): it goes on by itself. */
    val storageWaits: Boolean = false,
    /** A scanned or tapped invite, verified by the hub, waiting for "Add & Yo" (not saved). */
    val invitation: Invitation? = null,
    /** A service to connect, waiting for "Allow" (not saved). */
    val connecting: ConnectRequest? = null,
    /** A contact whose account key changed (spec 2.1), said once in a dialog; `confirm`: their Yos wait for it (was verified). */
    val keyChanged: KeyChange? = null,
    /** A group with nobody else in it any more, after a Yo to it: asked whether to delete it (iOS). */
    val emptyGroup: Friend? = null,
    /** A bar that said "Not Delivered" and was tapped: asked what to do with it. */
    val undelivered: Friend? = null,
    /** The list's top line from the core: "Offline", a failed send's words (tap: try again), else none. */
    val banner: String? = null,
    /** An unread reply from the Yo team in the support chat (`/v1/help`, by the install id): the red dot on the menu,
     *  Send Feedback until the chat is opened. */
    val supportUnread: Boolean = false,
    val deviceAdded: Boolean = false,
    /** This device was off so long that its inbox was full (`takeMissed`): said once. */
    val yosMissing: Boolean = false,
    /** Counts the account's devices that came or went, as this one hears of it. */
    val devicesChanged: Int = 0,
    /** The hub no longer takes this device ([HubRefusals]); [refusedLater]: "Not Now", until Yo comes to the front again. */
    val refused: Boolean = false, val refusedLater: Boolean = false,
    /** Counts a service's answers (connected, ended): Settings › Services reads them again. */
    val connectionsChanged: Int = 0,
) {
    /** A device more: the bar, which may still stand from the one before, and what rests on their number. */
    fun withDevice() = copy(deviceAdded = true, devicesChanged = devicesChanged + 1)
    /** The account cannot be opened, for good: also after waiting for the hub, whose page would else stay for ever. */
    fun cannotOpen(why: String, cause: Exception? = null) =
        copy(loading = false, waiting = null, storageWaits = false, broken = true, brokenBy = cause?.let(YoWork::fallbackCode), error = why)
    /** Not opened for now, for the storage's sake: nothing is broken and nobody is signed out. */
    fun storageInTheWay(why: String) = copy(loading = false, updating = false, waiting = why, storageWaits = true)
    /** What a push's fallback counts meanwhile: why, by the exception's kind, never its text. */
    val brokenCode: String get() = listOfNotNull("stateBroken", brokenBy).joinToString("/")
    /** What the list and the screens over it draw: without the counters and clocks every Yo and every sync change
     *  (stats, last sync). A Yo then recomposes the list once, not three or four times (each 4-16 ms on the A34). */
    fun forScreen() = copy(sent = 0, received = 0, byFriend = emptyMap(), lastSent = emptyMap(), lastReceived = emptyMap(), lastSync = null)
    /** Wanted in Google's cloud but not there (no screen lock, or Google's backup off): tried again in front. */
    val backupMissing: Boolean get() = googleBackup && !backedUp
    /** A way back the person has themselves, on any phone: a passkey or a recovery key they saved. */
    val hasOwnWay: Boolean get() = recoveryPasskey || passkeyBefore || recoveryKeyOn
    /** The one rule of the red dot "secure your account" (iOS `needsWayBack`), on the Yo button and along the way in
     *  Settings: nothing at all brings the account back, not Google's cloud copy either. */
    val needsWayBack: Boolean get() = RecoveryRules.needsWayBack(cloud = cloudOpens, own = hasOwnWay)
    /** The recovery key can bring the account back, and the person has it: the switch and the dot alike. */
    val recoveryKeyOn: Boolean get() = RecoveryRules.keyOn(hasVault, recoveryConfirmed, secured, recoverySaved)
    /** What the ways back rest on (`WaysBack`): any of it changed, and Security reads them again. The vault here, its
     *  recovery key and passkeys, this phone's own cloud copy, and the devices. */
    val waysKey: List<Any> get() = listOf(hasVault, secured, recoverySaved, recoveryConfirmed, recoveryPasskey, backedUp, devicesChanged)
    /** The ways back as the vault's [doors] say, wherever this phone comes to hold it or reads it anew. */
    fun showing(vault: Boolean, doors: List<uniffi.yo.YoVaultDoor>): AppState {
        if (!vault) return copy(hasVault = false, recoveryConfirmed = false)
        val key = doors.firstOrNull { it.kind.toInt() == 1 }
        return copy(hasVault = true, secured = secured || key != null, recoveryConfirmed = key?.confirmed == true,
            recoveryPasskey = doors.any { it.kind.toInt() == 2 }, passkeyBefore = passkeyBefore && doors.none { it.kind.toInt() == 2 })
    }
}

data class KeyChange(val friend: Friend, val confirm: Boolean)

/** An invite's friend, as the hub spells it: `known` when already on the list. */
data class Invitation(val name: String, val user: String?, val known: Boolean,
    /** What is wrong instead ("No Such User", "That’s You"): the dialog says so, with only OK. */
    val problem: String? = null,
    /** The account key their code said and the hub names too: noted once they are on the list. */
    val key: ByteArray? = null)

fun JSONObject.longMap(key: String): Map<String,Long> = optJSONObject(key)?.let { values -> values.keys().asSequence().associateWith { values.getLong(it) } }.orEmpty()
