package app.justyo.android

import android.app.Application
import android.content.Context
import android.net.ConnectivityManager
import android.os.Build
import android.os.SystemClock
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import androidx.camera.camera2.Camera2Config
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraXConfig
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit
import uniffi.yo.YoException

class YoApplication : Application(), CameraXConfig.Provider, androidx.work.Configuration.Provider {
    /** WorkManager with its own store not to be written (this phone full) ended Yo at every start: Yo goes on, and it looks
     *  again at the next start. Any other failure of it ends Yo as before. */
    override val workManagerConfiguration get() = androidx.work.Configuration.Builder()
        .setInitializationExceptionHandler(::workFailed).setSchedulingExceptionHandler(::workFailed).build()
    private fun workFailed(error: Throwable) {
        if (!workStorageInTheWay(error)) throw error
        android.util.Log.w("Yo", "WorkManager: its storage is in the way: ${(error.cause ?: error).javaClass.simpleName}")
    }

    override fun getCameraXConfig(): CameraXConfig {
        val default = Camera2Config.defaultConfig()
        val manager = getSystemService(CameraManager::class.java)
        // Some devices advertise both camera features but expose only one facing.
        val facing = runCatching {
            manager.cameraIdList.mapNotNull {
                manager.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING)
            }.distinct().singleOrNull()
        }.getOrNull()
        val limiter = when (facing) {
            CameraCharacteristics.LENS_FACING_FRONT -> CameraSelector.DEFAULT_FRONT_CAMERA
            CameraCharacteristics.LENS_FACING_BACK -> CameraSelector.DEFAULT_BACK_CAMERA
            else -> return default
        }
        return CameraXConfig.Builder.fromConfig(default).setAvailableCamerasLimiter(limiter).build()
    }

    override fun onCreate() {
        super.onCreate()
        // At each start, as its own initializer did (AndroidManifest.xml): what was planned before a force stop is again.
        WorkManager.getInstance(this)
        Hub.init(this)
        Quic.start(this)
        if (Build.VERSION.SDK_INT >= 35) appScope.launch { publishWidgetPreviews(this@YoApplication) }
        Push.init(this)
    }

    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    val repository by lazy {
        Repository(this, appScope).also { it.start() }
    }
}

internal val Context.repository: Repository
    get() = (applicationContext as YoApplication).repository

class YoWork(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val repo = applicationContext.repository
        val state = repo.state.first { !it.loading }
        if (state.broken) {
            if (inputData.getBoolean("urgent", false)) repo.pushFallback(state.brokenCode)
            return@withContext Result.failure()
        }
        // The storage is in the way of the account: this work again later, a widget's tap is not lost.
        if (state.storageWaits) {
            if (runAttemptCount == 0 && inputData.getBoolean("urgent", false)) repo.pushFallback("save")
            return@withContext Result.retry()
        }
        if (state.username == null) return@withContext Result.success()
        val began = repo.sessions.now
        try {
            when (inputData.getString("action")) {
                "token" -> {
                    val taken = repo.push.send()
                    if (taken != null) Push.accepted(applicationContext, taken)
                    else if (repo.pushRefused.value) Push.refused(applicationContext)
                }
                "inbox" -> syncWithRetries(repo)
                // Later and later, up to every five hours; what fails for good ends by itself (`Backoff`).
                "left" -> if (repo.finishSends()) cancelLeftAgain(applicationContext) else return@withContext Result.retry()
                "left-again" -> repo.finishSends()
                "send" -> repo.sendWidgetYo(id, inputData.getString("friend"), inputData.getString("account"), inputData.getBoolean("latest", false),
                    unknown = mayHaveGone(runAttemptCount, inputData.getLong("at", 0), System.currentTimeMillis()))
                "check" -> check(look = { Push.check(applicationContext) }, online = online(applicationContext),
                    fetch = repo::syncPush, later = { enqueueFetch(applicationContext) })
                "fetch" -> { repo.syncPush(); Push.check(applicationContext) }
                "deferred" -> repo.syncPush()
                "look" -> Push.look(applicationContext)
                "unsent" -> repo.noteUnsent()
                "seen" -> inputData.getString("friend")?.let { repo.markSeenFromNotification(it, inputData.getString("account")) }
                "shade" -> repo.notificationsSettled()
                else -> return@withContext Result.failure()
            }
            Result.success()
        } catch (e: CancellationException) {
            throw e
        } catch (_: YoException.Replaced) {
            if (began != null) repo.signOut(replaced = true, only = began.id)
            Result.failure()
        } catch (e: Exception) {
            if (runAttemptCount == 0 && inputData.getBoolean("urgent", false)) repo.pushFallback(fallbackCode(e), began)
            if (runAttemptCount < 4) Result.retry() else Result.failure()
        }
    }

    /** As Signal's fetch after a push: the inbox pass is tried again while the phone's network wakes up (out of Doze,
     *  back on Wi-Fi: its first requests fail at once), for up to a minute, before the fallback says a Yo may have
     *  come. Two tries 3 s apart showed it for a network that took longer, and the Yo came with WorkManager's retry. */
    private suspend fun syncWithRetries(repo: Repository) {
        val deadline = SystemClock.elapsedRealtime() + 60_000
        for (pause in INBOX_PAUSES) {
            try { return repo.syncPush() } catch (e: Exception) {
                if (e is CancellationException || e is YoException.Replaced) throw e
                if (SystemClock.elapsedRealtime() + pause > deadline) throw e
            }
            kotlinx.coroutines.delay(pause)
        }
        repo.syncPush()
    }

    companion object {
        private val INBOX_PAUSES = listOf(2_000L, 4_000L, 8_000L, 15_000L, 25_000L)

        /** The counted fallback's code: what the last inbox pass failed with (iOS's codes), never a message. */
        fun fallbackCode(error: Throwable): String = when (error) {
            is YoException.Network -> "network"
            is YoException.Refused -> "hubStatus/${error.status}"
            is YoException.Protocol -> "protocol"
            is YoException.State -> "state"
            is YoException.Save -> "save"
            is YoException -> error::class.simpleName.orEmpty().replaceFirstChar { it.lowercase() }
            else -> "other/${error.javaClass.simpleName}"
        }

        fun enqueue(context: Context, action: String, friend: String? = null, account: String? = null,
                    urgent: Boolean = false, expedited: Boolean = false, latest: Boolean = false): java.util.UUID {
            val builder = OneTimeWorkRequestBuilder<YoWork>()
                .setInputData(workDataOf("action" to action, "friend" to friend, "account" to account, "urgent" to urgent, "latest" to latest,
                    "at" to System.currentTimeMillis()))
            if (action == "left") builder.setConstraints(Constraints(requiredNetworkType = NetworkType.CONNECTED))
            // With the battery saver on Android gives a plain worker no network until Yo is opened. An expedited one gets it, but
            // from a daily share the pushes need too: only then.
            if (expedited || action == "left" && context.getSystemService(android.os.PowerManager::class.java).isPowerSaveMode)
                builder.setExpedited(androidx.work.OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            val manager = WorkManager.getInstance(context)
            val work = builder.build()
            when (action) {
                "send" -> manager.enqueue(work)
                // The newest token request replaces one still waiting: appended, it waited behind a retry that
                // WorkManager timed by the wall clock, and after the clock was set back (hours ahead before) the hub
                // got no token, so no push, for those hours. Asking for the token again is harmless.
                "token" -> manager.enqueueUniqueWork("yo-token", ExistingWorkPolicy.REPLACE, work)
                // The same for a push's inbox pass: one waiting (a retry WorkManager times by the wall clock, and
                // after the clock was set back and a restart, for hours: no Yo was notified meanwhile) is replaced
                // and the new one runs now; one running is followed, not cut (what it took in would go unnotified).
                // So for what is still on its way as Yo is left; but there one not tried yet stays: Yo may end right now,
                // the old one cancelled and the new one not planned.
                "inbox", "left" -> {
                    val there = runCatching { manager.getWorkInfosForUniqueWork("yo-$action").get(2, TimeUnit.SECONDS) }.getOrNull()
                    if (action == "left") if (there != null && comesSoon(there.map { it.state to it.runAttemptCount })) return there.first().id
                    manager.enqueueUniqueWork("yo-$action", inboxPolicy(there?.map { it.state }), work)
                    if (action == "left") enqueueLeftAgain(context)
                }
                else -> manager.enqueueUniqueWork("yo-$action", ExistingWorkPolicy.APPEND_OR_REPLACE, work)
            }
            return work.id
        }

        /** A tap's work that ran before (stopped, or Yo ended in it), so long ago that the core may have forgotten its number (it
         *  keeps one for an hour at least): without one there, nobody knows whether its Yo went. */
        internal fun mayHaveGone(attempt: Int, at: Long, now: Long) = attempt > 0 && now - at !in 0..55 * 60_000L

        /** floss, with a push app: once an hour, for a push app that went quiet or was stopped. UPDATE: its hour goes on,
         *  and one from a build before loses its network condition. */
        fun enqueueCheck(context: Context) {
            WorkManager.getInstance(context).enqueueUniquePeriodicWork("yo-check", ExistingPeriodicWorkPolicy.UPDATE, checkRequest())
        }

        /** Never with a network condition: a Samsung freezes Yo in the background and takes its network away, so Android
         *  held the work back, though the phone was online (#21). */
        internal fun checkRequest() = PeriodicWorkRequestBuilder<YoWork>(1, TimeUnit.HOURS)
            .setInitialDelay(1, TimeUnit.HOURS)
            .setInputData(workDataOf("action" to "check")).build()

        /** The check's fetch, once there is a network: waiting costs nothing, and the next hour's check tries by itself. */
        private fun enqueueFetch(context: Context) {
            WorkManager.getInstance(context).enqueueUniqueWork("yo-fetch", ExistingWorkPolicy.KEEP, fetchRequest())
        }

        internal fun fetchRequest() = OneTimeWorkRequestBuilder<YoWork>()
            .setConstraints(Constraints(requiredNetworkType = NetworkType.CONNECTED))
            .setInputData(workDataOf("action" to "fetch")).build()

        /** First [look], at what the phone itself knows (the push app stopped or gone): no network needed. Then [fetch] as a
         *  wake would, and [look] again: a Yo that waited shows that the push app wakes Yo no more. */
        internal suspend fun check(look: () -> Unit, online: Boolean, fetch: suspend () -> Unit, later: () -> Unit) {
            look()
            if (!online) return later()
            try { fetch() } catch (_: YoException.Network) { return later() }
            look()
        }

        /** A network Yo itself may use now: none while Android or the phone's maker blocks it. */
        private fun online(context: Context) = context.getSystemService(ConnectivityManager::class.java).activeNetwork != null

        fun cancelCheck(context: Context) {
            val manager = WorkManager.getInstance(context)
            manager.cancelUniqueWork("yo-check"); manager.cancelUniqueWork("yo-fetch")
        }

        /** Yo was left with something unsent: a look in 15 minutes from now, needing no network. */
        fun enqueueUnsent(context: Context) {
            WorkManager.getInstance(context).enqueueUniqueWork("yo-unsent", ExistingWorkPolicy.REPLACE,
                OneTimeWorkRequestBuilder<YoWork>().setInitialDelay(UnsentNote.AFTER_MS, TimeUnit.MILLISECONDS)
                    .setInputData(workDataOf("action" to "unsent")).build())
        }
        fun cancelUnsent(context: Context) { WorkManager.getInstance(context).cancelUniqueWork("yo-unsent") }

        /** `Push.look` in [delayMs]; [again]: from the look running now, which a replacement would cut off. */
        fun enqueueLook(context: Context, delayMs: Long, again: Boolean) {
            WorkManager.getInstance(context).enqueueUniqueWork("yo-look", if (again) ExistingWorkPolicy.APPEND_OR_REPLACE else ExistingWorkPolicy.REPLACE,
                OneTimeWorkRequestBuilder<YoWork>().setInitialDelay(delayMs, TimeUnit.MILLISECONDS)
                    .setInputData(workDataOf("action" to "look")).build())
        }

        /** A Yo taken from the hub waits for its sender's new device to be looked up: the inbox pass again in [delayMs], as no
         *  other push comes for it. */
        fun enqueueDeferred(context: Context, delayMs: Long) {
            val manager = WorkManager.getInstance(context)
            manager.enqueueUniqueWork("yo-deferred", inboxPolicy(runCatching {
                manager.getWorkInfosForUniqueWork("yo-deferred").get(2, TimeUnit.SECONDS).map { it.state }
            }.getOrNull()), OneTimeWorkRequestBuilder<YoWork>().setInitialDelay(delayMs, TimeUnit.MILLISECONDS)
                .setConstraints(Constraints(requiredNetworkType = NetworkType.CONNECTED))
                .setInputData(workDataOf("action" to "deferred")).build())
        }

        /** Yo swiped away as "left" was running already: Android counts it as ended and plans it again, but may not look at
         *  what it planned until something else is due (Android 16: not in 25 minutes). So something else is. */
        private fun enqueueLeftAgain(context: Context) {
            WorkManager.getInstance(context).enqueueUniqueWork("yo-left-again", ExistingWorkPolicy.REPLACE,
                OneTimeWorkRequestBuilder<YoWork>().setInitialDelay(1, TimeUnit.MINUTES)
                    .setConstraints(Constraints(requiredNetworkType = NetworkType.CONNECTED))
                    .setInputData(workDataOf("action" to "left-again")).build())
        }
        private fun cancelLeftAgain(context: Context) { WorkManager.getInstance(context).cancelUniqueWork("yo-left-again") }

        /** Among the ones there ([works]: state and tries) is one not tried yet, with no wait of WorkManager's own before it. */
        internal fun comesSoon(works: List<Pair<WorkInfo.State, Int>>) = works.any { it.first == WorkInfo.State.ENQUEUED && it.second == 0 } ||
            works.any { it.first == WorkInfo.State.RUNNING } && works.any { it.first == WorkInfo.State.BLOCKED }

        /** How a push's inbox pass joins the ones there ([states], null if unknown): after one running, else instead. */
        internal fun inboxPolicy(states: List<WorkInfo.State>?): ExistingWorkPolicy =
            if (states == null || WorkInfo.State.RUNNING in states) ExistingWorkPolicy.APPEND_OR_REPLACE
            else ExistingWorkPolicy.REPLACE
    }
}

/** F-Droid: the hub takes no UnifiedPush address (its app has it off), or not this one: `400` (spec 4.2). */
internal fun pushRefused(e: YoException): Boolean = BuildConfig.FLOSS && e is YoException.Refused && e.status.toInt() == 400

/** What wakes Yo now: the push app, its own connection, or neither (then a notification asks to open Yo). */
internal enum class Way { PUSH, CONNECTION, NONE }
