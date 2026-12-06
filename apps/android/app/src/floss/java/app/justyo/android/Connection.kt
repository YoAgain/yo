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
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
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

    /** The distributor's endpoint, the token the hub is given (platform 4). */
    @Suppress("UNUSED_PARAMETER")
    fun token(context: Context, renew: Boolean = false): String? = prefs(context).getString(ENDPOINT, null)

    /** At sign-in and every foreground: (re)registers with the distributor, which answers in `YoUnifiedPushService`. */
    @Synchronized fun register(context: Context) {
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
    fun distributorLabel(context: Context): String? = UnifiedPush.getSavedDistributor(context)?.let { name ->
        runCatching {
            val apps = context.packageManager
            apps.getApplicationLabel(apps.getApplicationInfo(name, PackageManager.ApplicationInfoFlags.of(0))).toString()
        }.getOrNull()
    }

    /** Endpoint gone (distributor uninstalled, registration refused or ended): true if there was one. */
    @Synchronized internal fun forget(context: Context): Boolean {
        val had = token(context) != null
        prefs(context).edit { remove(ENDPOINT); remove(ACCEPTED) }
        return had
    }

    @Synchronized internal fun newEndpoint(context: Context, url: String) {
        prefs(context).edit { putString(ENDPOINT, url) }
        if (url != prefs(context).getString(ACCEPTED, null)) startService(context)
        YoWork.enqueue(context, "token")
    }

    internal fun startService(context: Context) {
        // Refused in the background (Android's limits on starting a foreground service): the next foreground starts it.
        try { context.startForegroundService(Intent(context, YoConnectionService::class.java)) }
        catch (_: ForegroundServiceStartNotAllowedException) {}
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

/** The hub's wake (`{"yo":1,"urgent":true}`, spec 4.2): urgent unless it says otherwise. Any message wakes. */
internal fun unifiedPushUrgent(content: ByteArray): Boolean = !content.decodeToString().contains("\"urgent\":false")

class YoUnifiedPushService : PushService() {
    override fun onNewEndpoint(endpoint: PushEndpoint, instance: String) = Push.newEndpoint(this, endpoint.url)

    override fun onMessage(message: PushMessage, instance: String) {
        YoWork.enqueue(this, "inbox", urgent = unifiedPushUrgent(message.content), expedited = true)
    }

    override fun onRegistrationFailed(reason: FailedReason, instance: String) = lost()

    override fun onUnregistered(instance: String) = lost()

    override fun onTempUnavailable(instance: String) = Push.startService(this)

    /** No endpoint any more: the hub forgets it, the connection takes over. */
    private fun lost() {
        if (Push.forget(this)) YoWork.enqueue(this, "token")
        Push.startService(this)
    }
}

class ConnectionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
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
        val channel = NotificationChannel("connection", getString(R.string.connection_channel), NotificationManager.IMPORTANCE_LOW)
        channel.setSound(null, null)
        channel.setShowBadge(false)
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(this, channel.id)
            .setSmallIcon(R.drawable.ic_yo_monochrome)
            .setContentTitle(getString(R.string.connection_channel))
            .setContentText(getString(R.string.connection_notification))
            .setContentIntent(open).setOngoing(true).build()
        // A restart Android refuses to promote (battery restricted): no crash, the next foreground starts it again.
        try { startForeground(2, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE) }
        catch (_: ForegroundServiceStartNotAllowedException) { stopSelf() }
    }

    /** Each start looks again: a start at boot before the sign-in stops, a later one after it keeps the connection. */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        scope.launch {
            val state = repository.state.first { !it.loading }
            if (state.username == null || state.broken) stopSelf(startId) else repository.keepConnection(true)
        }
        return START_STICKY
    }
    override fun onBind(intent: Intent?): IBinder? = null
    override fun onDestroy() {
        scope.cancel()
        repository.keepConnection(false)
        super.onDestroy()
    }
}
