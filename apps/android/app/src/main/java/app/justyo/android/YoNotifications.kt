package app.justyo.android

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.os.SystemClock
import android.provider.Settings
import android.widget.Toast
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.app.RemoteInput
import androidx.core.content.LocusIdCompat
import androidx.core.graphics.drawable.IconCompat
import androidx.core.net.toUri
import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalContext
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import uniffi.yo.ListKind
import uniffi.yo.ProductText
import uniffi.yo.productAndroidNotificationLine
import uniffi.yo.productNotificationConversationLine
import uniffi.yo.productNotificationSounds

@Composable
internal fun contextNotificationsEnabled(): Boolean =
    LocalContext.current.getSystemService(NotificationManager::class.java).areNotificationsEnabled()

internal fun openNotificationSettings(context: Context) {
    val settings = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
        .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
    try {
        context.startActivity(settings)
    } catch (_: ActivityNotFoundException) {
        val appDetails = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, "package:${context.packageName}".toUri())
        try {
            context.startActivity(appDetails)
        } catch (_: ActivityNotFoundException) {
            Toast.makeText(context, R.string.notification_settings_unavailable, Toast.LENGTH_SHORT).show()
        }
    }
}

/** Yo's notifications: `YoShade` says which and when, here they are made. In turn, never on the main thread. */
internal class YoNotifications(private val context: Context, private val scope: CoroutineScope, over: (Long) -> Boolean) : Shade {
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val alert = "yo_alerts"
    private val silent = "yo_followups"

    // The channels from the start, not with the first Yo: Yo's notification settings list them (sound, importance)
    // before anything came, and with notifications first turned off they are there once turned on.
    init {
        manager.createNotificationChannels(listOf(
            NotificationChannel(alert, context.getString(R.string.yo_notification_channel), NotificationManager.IMPORTANCE_DEFAULT).apply {
                enableVibration(true)
                setSound("android.resource://${context.packageName}/raw/yo".toUri(),
                    AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION).build())
            },
            NotificationChannel(silent, context.getString(R.string.yo_followup_channel), NotificationManager.IMPORTANCE_LOW),
        ))
    }

    private val shade = YoShade(this, over, SystemClock::elapsedRealtime)
    private val lock = Mutex()
    private var settling: Job? = null
    private var working = false
    private val sooner = Channel<Unit>(Channel.CONFLATED)
    private val waits = MutableStateFlow(false)

    /** Not cut short: a Yo is taken in once, and what is to be notified would be lost. */
    private suspend fun <T> turn(work: YoShade.() -> T): T = withContext(NonCancellable + Dispatchers.IO) {
        lock.withLock { shade.work().also { waits.value = shade.waits } }
    }
    /** `work`, then what is due now; the rest follows (`settled`). */
    private suspend fun <T> post(work: YoShade.() -> T): T = turn {
        val done = work()
        var wait = step() ?: return@turn done
        // Android ends the process a moment after the push's work; work of its own, so the next push does not wait for it.
        if (!settled && !working) { working = true; YoWork.enqueue(context, "shade", expedited = true) }
        if (settling != null) { sooner.trySend(Unit); return@turn done }
        settling = scope.launch(Dispatchers.IO) {
            while (true) {
                withTimeoutOrNull(wait) { sooner.receive() }
                wait = turn { step().also { if (it == null) { settling = null; working = false } } } ?: break
            }
        }
        done
    }
    /** Every number is up to date. */
    suspend fun settled() { turn { settling }?.join() }
    /** Every Yo shown so far is notified, its number aside: until then the core keeps them for the next process. */
    suspend fun posted() { waits.first { !it } }

    /** [of]: the session they came in. */
    suspend fun show(yos: List<YoNews>, of: Long?) {
        if (yos.isEmpty() || !manager.areNotificationsEnabled()) return
        if (manager.getNotificationChannel(alert)?.importance == NotificationManager.IMPORTANCE_NONE) return
        post { came(yos, of) }
    }
    suspend fun restore(saved: JSONObject?) = post { restore(saved) }
    suspend fun save(): JSONObject = turn { save() }
    /** The threads with a notification now (a user id, or "group:" and a group id). */
    suspend fun threads(): Set<String> = turn { threads() }
    /** After the session's end. */
    suspend fun clear() = turn { clear(); manager.cancelAll() }
    /** Whether any had one. */
    suspend fun clear(threads: Collection<String>): Boolean = post { seen(threads) }
    /** Another device of this account showed `thread` through the message sent at `throughMs`. */
    suspend fun clearSeen(thread: String, throughMs: Long): Boolean = post { seen(thread, throughMs) }

    override fun standing(): Standing {
        val (conversations, others) = manager.activeNotifications.partition { it.tag?.startsWith(CONVERSATION) == true }
        return Standing(conversations.map { shown ->
            val extras = shown.notification.extras
            YoTalk(shown.tag.removePrefix(CONVERSATION), extras.getBoolean(REQUEST)).apply {
                ids += extras.getStringArray(IDS).orEmpty()
                first = extras.getString(FIRST) ?: ids.firstOrNull().orEmpty()
                extras.getIntArray(COUNTS)?.let { it.copyInto(kinds, endIndex = minOf(it.size, kinds.size)) }
                    // Posted by a build of before: one number per Yo.
                    ?: extras.getIntArray(KINDS)?.forEach { if (it in kinds.indices) kinds[it]++ }
                line = extras.getString(LINE).orEmpty()
                // One posted by a build without ids: by when it was posted.
                last = ids.maxOfOrNull(YoShade::sentAt)?.takeIf { it > 0 } ?: shown.postTime
                notification = shown.notification
            }
        }, others.firstOrNull { it.tag == SUMMARY }?.let { it.notification.extras.getStringArray(NAMES).orEmpty().toSet() }, others.count { it.tag != SUMMARY })
    }

    // Nobody to name ("You may have received a Yo", the push's fallback among them): the line alone, not a
    // conversation with a made-up "Someone: Yo" in it.
    private val YoNews.groupName get() = friend?.takeIf { it.group != null }?.name
    private val YoNews.anonymous get() = name == null && groupName == null

    /** The conversation's line counts its Yos: "5× Yo from Leo · 1 photo" (the core's line). */
    override fun line(talk: YoTalk): String = talk.news.last().let { yo ->
        if (yo.anonymous) productAndroidNotificationLine(null, null, yo.kind, Words)
        else productNotificationConversationLine(talk.count.toUInt(), talk.kinds[ListKind.PHOTO.ordinal].toUInt(),
            talk.kinds[ListKind.VIDEO.ordinal].toUInt(), yo.name ?: copy(ProductText.SOMEONE), yo.groupName, false, Words)
    }

    /** One notification per conversation, updated in place (MessagingStyle, as Android's messaging guidance has it). */
    @SuppressLint("MissingPermission")
    override fun post(talk: YoTalk, rings: Boolean) {
        val shown = talk.notification
        val yo = talk.news.lastOrNull()
        val sounds = rings && productNotificationSounds(listOf(talk.thread)).first()
        // Brought up to a saved number (`YoShade.restore`): only that changes.
        val builder = if (yo == null) NotificationCompat.Builder(context, shown ?: return) else NotificationCompat.Builder(context, alert)
            .setSmallIcon(R.drawable.ic_yo_monochrome)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setContentIntent(openYo())
            .setAutoCancel(true)
            .setGroup(GROUP)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
        if (yo?.friend != null && !yo.anonymous) converse(builder, talk, yo, yo.friend, shown)
        builder.setContentTitle(talk.line).setNumber(talk.count)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
            .setOnlyAlertOnce(!sounds).setSilent(!sounds)
            .addExtras(android.os.Bundle().apply {
                putString(FIRST, talk.first)
                putStringArray(IDS, talk.ids.toTypedArray())
                putIntArray(COUNTS, talk.kinds.copyOf())
                putString(LINE, talk.line)
                putBoolean(REQUEST, talk.request)
            })
        talk.notification = builder.build().also {
            // Notification permission may be revoked between checking and posting.
            try { manager.notify("$CONVERSATION${talk.thread}", 1, it) } catch (_: SecurityException) { }
        }
    }

    private fun converse(builder: NotificationCompat.Builder, talk: YoTalk, last: YoNews, friend: Friend, shown: Notification?) {
        val group = last.groupName
        val me = Person.Builder().setKey(last.account).setName(context.getString(R.string.notification_you)).build()
        val style = NotificationCompat.MessagingStyle(me).setGroupConversation(group != null)
        if (group != null) style.setConversationTitle(friend.shortcutLabel)
        // It keeps its messages until it is opened or cleared.
        shown?.let { NotificationCompat.MessagingStyle.extractMessagingStyleFromNotification(it) }
            ?.messages?.forEach { style.addMessage(it) }
        val people = HashMap<String?, Person>()
        for (yo in talk.news) {
            val person = people.getOrPut(yo.sender) { Person.Builder().setKey(yo.sender).setName(yo.name ?: copy(ProductText.SOMEONE))
                .setIcon(Avatars.icon(context, yo.name.orEmpty(), yo.color)).build() }
            val sign = when (yo.kind) { ListKind.PHOTO -> " 📷"; ListKind.VIDEO -> " 🎥"; else -> "" }
            style.addMessage(copy(ProductText.YO) + sign, yo.at, person)
        }
        builder.setStyle(style)
        if (friend.shortcutEligible) {
            pushConversation(context, friend, last.rank)
            builder.setShortcutId(friend.key).setLocusId(LocusIdCompat(friend.key))
        }
        if (last.account != null) addActions(builder, talk.thread, friend.key, last.account)
    }

    private fun openYo(): PendingIntent = PendingIntent.getActivity(context, 0,
        Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(StuckOffline.OPENED_BY_NOTIFICATION, true), PendingIntent.FLAG_IMMUTABLE)

    fun mayNoteUnsent() = manager.areNotificationsEnabled() && manager.getNotificationChannel(silent)?.importance != NotificationManager.IMPORTANCE_NONE
    fun notesUnsent() = manager.activeNotifications.any { it.tag == UNSENT }
    /** "Yo Not Sent Yet", for all of them; silent, no names. */
    @SuppressLint("MissingPermission")
    fun unsent(on: Boolean) {
        if (!on) return manager.cancel(UNSENT, 1)
        val open = PendingIntent.getActivity(context, 1, Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
        val note = NotificationCompat.Builder(context, silent)
            .setSmallIcon(R.drawable.ic_yo_monochrome)
            .setContentTitle(context.getString(R.string.unsent_note_title)).setContentText(context.getString(R.string.unsent_note_text))
            .setContentIntent(open).setAutoCancel(true).setSilent(true).setOnlyAlertOnce(true)
            .build()
        try { manager.notify(UNSENT, 1, note) } catch (_: SecurityException) { }
    }

    override fun cancel(thread: String) = manager.cancel("$CONVERSATION$thread", 1)

    private fun addActions(builder: NotificationCompat.Builder, thread: String, friend: String, account: String) {
        fun broadcast(action: String, mutable: Boolean): PendingIntent? {
            val intent = Intent(context, YoBackReceiver::class.java).setAction(action)
                .setData(android.net.Uri.fromParts("yo-notification", thread, null))
                .putExtra("friend", friend).putExtra("account", account).putExtra("thread", thread)
            return PendingIntent.getBroadcast(context, thread.hashCode(), intent,
                PendingIntent.FLAG_UPDATE_CURRENT or if (mutable) PendingIntent.FLAG_MUTABLE else PendingIntent.FLAG_IMMUTABLE)
        }
        val back = context.getString(R.string.yo_back_action)
        builder.addAction(NotificationCompat.Action.Builder(IconCompat.createWithResource(context, R.drawable.ic_notification_reply),
            back, broadcast(YoBackReceiver.ACTION, true))
            // A reply that is always a Yo: no text field on the phone (a tap sends it), while Android Auto and Wear still
            // see a reply action they can offer by voice.
            .addRemoteInput(RemoteInput.Builder("yo_reply").setLabel(back).setChoices(arrayOf(copy(ProductText.YO)))
                .setAllowFreeFormInput(false).build())
            .setAllowGeneratedReplies(false).setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_REPLY)
            .setShowsUserInterface(false).build())
        builder.addAction(NotificationCompat.Action.Builder(IconCompat.createWithResource(context, R.drawable.ic_notification_read),
            context.getString(R.string.notification_mark_read), broadcast(YoBackReceiver.MARK_READ, false))
            .setSemanticAction(NotificationCompat.Action.SEMANTIC_ACTION_MARK_AS_READ)
            .setShowsUserInterface(false).build())
    }

    /** The group's summary (Android bundles the conversations under it). */
    @SuppressLint("MissingPermission")
    override fun summary(talks: List<YoTalk>) {
        if (talks.isEmpty()) return manager.cancel(SUMMARY, 1)
        val lines = NotificationCompat.InboxStyle()
        // Those with no notification of their own first: this is all there is of them.
        talks.sortedBy { it.up }.take(LINES).forEach { lines.addLine(it.line) }
        val summary = NotificationCompat.Builder(context, silent)
            .setSmallIcon(R.drawable.ic_yo_monochrome)
            .setStyle(lines)
            .setContentIntent(openYo())
            .setAutoCancel(true)
            .setNumber(talks.sumOf { it.count.coerceAtLeast(1) })
            .addExtras(android.os.Bundle().apply { putStringArray(NAMES, talks.map { it.first }.toTypedArray()) })
            .setGroup(GROUP)
            .setGroupSummary(true)
            .setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .build()
        try { manager.notify(SUMMARY, 1, summary) } catch (_: SecurityException) { }
    }

    private companion object {
        const val CONVERSATION = "yo:"
        const val SUMMARY = "yo-summary"
        const val UNSENT = "yo-unsent"
        const val GROUP = "yo"
        /** More than any phone shows of it. */
        const val LINES = 50
        const val FIRST = "yo.first"
        const val IDS = "yo.ids"
        const val KINDS = "yo.kinds"
        const val COUNTS = "yo.counts"
        const val NAMES = "yo.names"
        const val LINE = "yo.line"
        const val REQUEST = "yo.request"
    }
}

/** A notification's "Yo Back" or "Mark as read": handled in the background, and the account's other devices told. */
class YoBackReceiver : android.content.BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val account = intent.getStringExtra("account")
        when (intent.action) {
            ACTION -> {
                val friend = intent.getStringExtra("friend") ?: return
                YoWork.enqueue(context, "send", friend = friend, account = account, expedited = true)
            }
            MARK_READ -> Unit
            else -> return
        }
        intent.getStringExtra("thread")?.let { thread ->
            val done = goAsync()
            context.repository.clearNotification(thread).invokeOnCompletion { done.finish() }
            // At once: the core reads the thread through its newest Yo when it runs, so a later run would take in
            // Yos that came after the tap.
            YoWork.enqueue(context, "seen", friend = thread, account = account, expedited = true)
        }
    }
    companion object {
        const val ACTION = "app.justyo.android.YO_BACK"
        const val MARK_READ = "app.justyo.android.MARK_READ"
    }
}
