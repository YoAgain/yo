package app.justyo.android

import android.app.Application
import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.content.edit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import org.unifiedpush.android.connector.FailedReason
import org.unifiedpush.android.connector.PushService
import org.unifiedpush.android.connector.UnifiedPush
import org.unifiedpush.android.connector.data.PushEndpoint
import org.unifiedpush.android.connector.data.PushMessage
import org.unifiedpush.android.connector.data.ResolvedDistributor

/**
 * How the floss build (F-Droid, no Google) is woken: UnifiedPush when a distributor (ntfy, …) is installed, else the
 * kept connection (`YoConnectionService`). The connection runs until the hub took the current endpoint (`accepted`):
 * a hub without UnifiedPush refuses it, and the phone is never left with neither. Its steps take turns (one lock):
 * an endpoint arriving while another is accepted cannot have its connection stopped.
 */
internal object Push {
    val PLATFORM: UByte = 4u
    private const val ENDPOINT = "endpoint"
    private const val ACCEPTED = "accepted"

    @Suppress("UNUSED_PARAMETER")
    fun init(app: Application) {}

    /** The token the hub is given (platform 4, spec 4.2): `ENDPOINT P256DH AUTH`, the distributor's endpoint and the
     *  Web Push key and auth secret the hub encrypts each wake to. */
    @Suppress("UNUSED_PARAMETER")
    fun token(context: Context, renew: Boolean = false): String? = prefs(context).getString(ENDPOINT, null)

    /** At sign-in and every foreground: (re)registers with the distributor, which answers in `YoUnifiedPushService`. */
    @Synchronized fun register(context: Context) {
        context.getSystemService(NotificationManager::class.java).cancel(HINT)
        if (distributor(context) == null) {
            if (forget(context)) YoWork.enqueue(context, "token")
            startService(context)
            return
        }
        UnifiedPush.register(context)
        val endpoint = token(context)
        if (endpoint != null && endpoint == prefs(context).getString(ACCEPTED, null)) stopService(context)
        else startService(context)
        if (endpoint != null) YoWork.enqueue(context, "token")
    }

    /** The hub took `token`: the connection is no longer needed for it. */
    @Synchronized fun accepted(context: Context, token: String) {
        prefs(context).edit { putString(ACCEPTED, token) }
        if (token == token(context)) stopService(context)
    }

    /** Signing out: no endpoint, no connection. Whether there was an endpoint the hub may still have. */
    @Synchronized fun unregister(context: Context): Boolean {
        val had = forget(context)
        UnifiedPush.unregister(context)
        stopService(context)
        return had
    }

    /** The distributor's name for Status ("ntfy"). */
    fun distributorLabel(context: Context): String? = UnifiedPush.getSavedDistributor(context)?.let { label(context, it) }

    /** The distributors installed besides Yo (package, name): Status › Push Via offers them. */
    fun distributors(context: Context): List<Pair<String, String>> =
        UnifiedPush.getDistributors(context).filter { it != context.packageName }.map { it to (label(context, it) ?: it) }

    /** The user's choice in Status › Push Via: Yo registers there and the old one lets go; the connection runs until
     *  the hub took the new endpoint. Our own list, not the library's `tryPickDistributor`: picking in Android's
     *  chooser for `unifiedpush://link` took the whole system down on Android 16 (seen on the emulator). */
    fun use(context: Context, distributor: String) {
        forget(context)
        UnifiedPush.saveDistributor(context, distributor)
        register(context)
    }

    /** The chosen distributor's name while it was never opened (or was force-stopped): Android delivers it nothing, so
     *  it cannot answer. Once it was opened, the next foreground registers again. */
    fun unopened(context: Context): String? = UnifiedPush.getSavedDistributor(context)?.takeIf { name ->
        runCatching {
            context.packageManager.getApplicationInfo(name, PackageManager.ApplicationInfoFlags.of(0)).flags and ApplicationInfo.FLAG_STOPPED != 0
        }.getOrDefault(false)
    }?.let { label(context, it) ?: it }

    private fun label(context: Context, name: String): String? = runCatching {
        val apps = context.packageManager
        apps.getApplicationLabel(apps.getApplicationInfo(name, PackageManager.ApplicationInfoFlags.of(0))).toString()
    }.getOrNull()

    /** Endpoint gone (distributor uninstalled, registration refused or ended): true if there was one. */
    @Synchronized internal fun forget(context: Context): Boolean {
        val had = token(context) != null
        prefs(context).edit { remove(ENDPOINT); remove(ACCEPTED) }
        return had
    }

    @Synchronized internal fun newEndpoint(context: Context, token: String) {
        prefs(context).edit { putString(ENDPOINT, token) }
        if (token != prefs(context).getString(ACCEPTED, null)) startService(context)
        YoWork.enqueue(context, "token")
    }

    /** False when Android refuses it (a foreground service started from the background): the next foreground does. */
    internal fun startService(context: Context): Boolean =
        try { context.startForegroundService(Intent(context, YoConnectionService::class.java)); true }
        catch (_: ForegroundServiceStartNotAllowedException) { false }

    /** The distributor dropped Yo in the background and the connection could not start: nothing wakes Yo until it is
     *  opened, so say so. Opening Yo (`register`) takes it away. */
    internal fun showHint(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(connectionChannel(context))
        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        manager.notify(HINT, Notification.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_yo_monochrome)
            .setContentTitle(context.getString(R.string.push_hint))
            .setContentIntent(open).setAutoCancel(true).build())
    }

    internal const val CHANNEL = "connection"
    internal const val HINT = 3
    /** The connection's own notification, the foreground service's: posted again under this id, never a second one. */
    internal const val CONNECTION = 2

    /** The connection's notification, while it runs. */
    internal fun connectionNotification(context: Context): Notification {
        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_yo_monochrome)
            .setContentTitle(context.getString(R.string.connection_channel))
            .setContentText(context.getString(R.string.connection_notification))
            .setContentIntent(open).setOngoing(true).setOnlyAlertOnce(true).build()
    }

    /** Notifications allowed (the first launch's question answered yes, after the connection started): Android showed
     *  no notification for the running connection until now, so it is posted again, in its place. */
    fun notificationsAllowed(context: Context) {
        if (YoConnectionService.running) showConnection(context)
    }

    /** The running connection's notification, (re)posted in its own place: shows it if Android held it back while
     *  notifications were not allowed yet; otherwise it replaces itself. */
    internal fun showConnection(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java)
        if (manager.areNotificationsEnabled()) manager.notify(CONNECTION, connectionNotification(context))
    }

    internal fun connectionChannel(context: Context) =
        NotificationChannel(CHANNEL, context.getString(R.string.connection_channel), NotificationManager.IMPORTANCE_LOW).apply {
            setSound(null, null)
            setShowBadge(false)
        }

    internal fun stopService(context: Context) {
        context.stopService(Intent(context, YoConnectionService::class.java))
    }

    private fun prefs(context: Context) = context.getSharedPreferences("unifiedpush", Context.MODE_PRIVATE)

    /** The saved distributor, else the system's default or only one; never a picker on its own. */
    private fun distributor(context: Context): String? = UnifiedPush.getSavedDistributor(context)
        ?: (UnifiedPush.resolveDefaultDistributor(context) as? ResolvedDistributor.Found)?.packageName
            ?.also { UnifiedPush.saveDistributor(context, it) }
}

/** The hub's wake (`{"yo":1,"urgent":true}`, spec 4.2), opened with the Web Push keys: urgent unless it says
 *  otherwise. A message that did not open (not the hub's) still fetches, but never counts as urgent. */
internal fun unifiedPushUrgent(content: ByteArray, decrypted: Boolean): Boolean =
    decrypted && !content.decodeToString().contains("\"urgent\":false")

/** The hub's token for an endpoint: none without the Web Push keys, since the hub sends only encrypted wakes. */
internal fun unifiedPushToken(url: String, pubKey: String?, auth: String?): String? =
    if (pubKey.isNullOrEmpty() || auth.isNullOrEmpty() || ' ' in url) null else "$url $pubKey $auth"

class YoUnifiedPushService : PushService() {
    override fun onNewEndpoint(endpoint: PushEndpoint, instance: String) {
        val token = unifiedPushToken(endpoint.url, endpoint.pubKeySet?.pubKey, endpoint.pubKeySet?.auth)
        if (token == null) lost() else Push.newEndpoint(this, token)
    }

    override fun onMessage(message: PushMessage, instance: String) {
        YoWork.enqueue(this, "inbox", urgent = unifiedPushUrgent(message.content, message.decrypted), expedited = true)
    }

    override fun onRegistrationFailed(reason: FailedReason, instance: String) = lost()

    override fun onUnregistered(instance: String) = lost()

    override fun onTempUnavailable(instance: String) {
        Push.startService(this)
    }

    /** No endpoint any more: the hub forgets it, the connection takes over. */
    private fun lost() {
        if (Push.forget(this)) YoWork.enqueue(this, "token")
        if (!Push.startService(this)) Push.showHint(this)
    }
}

class ConnectionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        // An app uninstalled (one of the few broadcasts a closed app still gets): asked for the saved distributor, the
        // library tells `YoUnifiedPushService.onUnregistered` if it was that one.
        if (intent.action == Intent.ACTION_PACKAGE_FULLY_REMOVED) { Push.distributorLabel(context); return }
        if (intent.action != Intent.ACTION_BOOT_COMPLETED && intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val app = context.applicationContext
        val pending = goAsync()
        CoroutineScope(SupervisorJob() + Dispatchers.IO).launch {
            try {
                runCatching {
                    val state = app.repository.state.first { !it.loading }
                    if (state.username != null && !state.broken) Push.register(app)
                }
            } finally {
                pending.finish()
            }
        }
    }
}

class YoConnectionService : Service() {
    private val scope = MainScope()

    override fun onCreate() {
        super.onCreate()
        val channel = Push.connectionChannel(this)
        getSystemService(NotificationManager::class.java).run { createNotificationChannel(channel); cancel(Push.HINT) }
        val notification = Push.connectionNotification(this)
        // A restart Android refuses to promote (battery restricted): no crash, the next foreground starts it again.
        // Android 13 has no special-use type; its plain start takes the manifest's type.
        try {
            if (Build.VERSION.SDK_INT >= 34) startForeground(Push.CONNECTION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            else startForeground(Push.CONNECTION, notification)
            running = true
        }
        catch (_: ForegroundServiceStartNotAllowedException) { stopSelf() }
    }

    /** Each start looks again: a start at boot before the sign-in stops, a later one after it keeps the connection. */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Started before notifications were allowed (the first launch), Android held its notification back: each start
        // (every foreground) shows it once they are, in its own place.
        if (running) Push.showConnection(this)
        scope.launch {
            val state = repository.state.first { !it.loading }
            if (state.username == null || state.broken) stopSelf(startId) else repository.keepConnection(true)
        }
        return START_STICKY
    }
    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        /** In the foreground now: its notification may be posted again (`Push.notificationsAllowed`). */
        @Volatile var running = false
            private set
    }
    override fun onDestroy() {
        running = false
        // A re-post racing the end (`showConnection`) leaves nothing behind.
        getSystemService(NotificationManager::class.java).cancel(Push.CONNECTION)
        scope.cancel()
        repository.keepConnection(false)
        super.onDestroy()
    }
}
