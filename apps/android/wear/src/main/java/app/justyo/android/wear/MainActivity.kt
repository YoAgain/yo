package app.justyo.android.wear

import android.content.Context
import android.graphics.Bitmap
import android.os.Bundle
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.VibratorManager
import android.provider.Settings
import android.util.Base64
import android.util.Log
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.wear.compose.foundation.lazy.ScalingLazyColumn
import androidx.wear.compose.foundation.lazy.itemsIndexed
import androidx.wear.compose.foundation.lazy.rememberScalingLazyListState
import androidx.wear.compose.material3.AppScaffold
import androidx.wear.compose.material3.Button
import androidx.wear.compose.material3.ButtonDefaults
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.Text
import app.justyo.android.BuildConfig
import app.justyo.android.CoreState
import app.justyo.android.Hub
import app.justyo.android.HubTransport
import app.justyo.android.R
import app.justyo.android.Vault
import app.justyo.android.allContacts
import app.justyo.android.allFriends
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.yo.MessageKind
import uniffi.yo.ProductLanguage
import uniffi.yo.ProductText
import uniffi.yo.StateDb
import uniffi.yo.StateDiagnostics
import uniffi.yo.YoClient
import uniffi.yo.YoContact
import uniffi.yo.YoEvent
import uniffi.yo.YoException
import uniffi.yo.YoLinked
import uniffi.yo.linkStart
import uniffi.yo.linkWait
import uniffi.yo.listBarTitle
import uniffi.yo.productText
import uniffi.yo.productWaitOf
import uniffi.yo.sendTarget

private const val TAG = "YoWear"
private val Amethyst = Color(0xFF9B59B6)
private val RowColors = listOf(
    0xFF1ABC9C, 0xFF2ECC71, 0xFF3498DB, 0xFF34495E,
    0xFF16A085, 0xFFF1C40F, 0xFF2980B9, 0xFF8E44AD,
).map { Color(it) }

/** [bot]: a service, "/" before its name, as on the phones. */
internal data class WatchFriend(val user: String, val name: String, val color: Int?, val bot: Boolean = false) {
    val title get() = listBarTitle(name, false, bot)
}

/** No name known here: asked of the hub (`askNames`). */
private val UNNAMED by lazy { productText(ProductText.YO_USER, ProductLanguage.ENGLISH) }

internal sealed interface LinkStep {
    data object Starting : LinkStep
    data class Waiting(val text: String, val deadline: Long) : LinkStep
    data object Registering : LinkStep
    data class Error(val message: String, val retryRegister: Boolean) : LinkStep
}

internal sealed interface WatchScreen {
    data object Loading : WatchScreen
    data class Link(val step: LinkStep) : WatchScreen
    data object Friends : WatchScreen
    data class Error(val message: String) : WatchScreen
}

internal data class WatchState(
    val screen: WatchScreen = WatchScreen.Loading,
    val friends: List<WatchFriend> = emptyList(),
    val rowStatus: Map<String, String> = emptyMap(),
    val lastYoFrom: String? = null,
)

/**
 * Standalone Wear OS session: opens the existing state DB on restart, or runs the device-link QR
 * flow to register this watch as its own linked device, then sends Yos and long-polls in the
 * foreground.
 *
 * TODO(push): no FCM push in this spike — add FCM in the watch, set notificationBridgeMode to
 * NO_BRIDGING, and post a local notification with a "Yo Back" action.
 */
internal class WatchSession(private val context: Context) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutable = MutableStateFlow(WatchState())
    val state = mutable.asStateFlow()

    private val vault by lazy { Vault(context) }
    private val coreState by lazy {
        CoreState(context, object : StateDiagnostics {
            override fun failure(kind: String) {
                Log.w(TAG, "state failure: $kind")
            }
        })
    }

    private val transport: HubTransport

    @Volatile private var client: YoClient? = null
    @Volatile private var resumed = false
    private var pausedAt = 0L
    private var started = false
    private var linkJob: Job? = null
    private var syncJob: Job? = null
    private val syncMutex = Mutex()
    private val replacing = Mutex()
    private val sendLocks = mutableMapOf<String, Mutex>()
    private val statusJobs = mutableMapOf<String, Job>()
    private var pendingBundle: YoLinked? = null

    init {
        Hub.init(context)  // as the phone: BuildConfig.HUB, direct only in a debug build with adb's yo_direct 1
        transport = HubTransport(
            unreachable = context.getString(R.string.hub_unreachable),
            unsupported = {
                scope.launch {
                    syncJob?.cancel()
                    syncJob = null
                    mutable.update { it.copy(screen = WatchScreen.Error("Please update Yo")) }
                }
            },
        )
    }

    fun start() {
        if (started) return
        started = true
        scope.launch { openOrLink() }
    }

    fun retryStartup() {
        scope.launch { openOrLink() }
    }

    fun onResume() {
        resumed = true
        if (pausedAt != 0L && SystemClock.elapsedRealtime() - pausedAt > 20_000L) {
            transport.forgetConnections()
        }
        startSyncIfReady()
    }

    fun onPause() {
        resumed = false
        pausedAt = SystemClock.elapsedRealtime()
        syncJob?.cancel()
        syncJob = null
    }

    private suspend fun openOrLink() {
        mutable.update { it.copy(screen = WatchScreen.Loading) }
        try {
            val restored = withContext(Dispatchers.IO) {
                val key = vault.read("state-key") ?: return@withContext null
                if (!coreState.exists()) return@withContext null
                val db = coreState.database(key)
                // A registration saved but not finished (a lost answer, the app killed) resumes in openDb.
                reopened(db, key)?.also(::pin)
            }
            if (restored != null) {
                attach(restored)
            } else {
                startLink()
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: YoException.DeviceLimit) {
            full(e)
        } catch (e: Exception) {
            mutable.update { it.copy(screen = WatchScreen.Error(errorText(e))) }
        }
    }

    /** The saved state's client; null when there is none, also when a registration waiting there never reached the hub
     *  (the core lets it go: `openDb`). */
    private fun reopened(db: StateDb, key: ByteArray): YoClient? {
        if (!db.hasState()) return null
        return try { YoClient.openDb(transport, db, key, false, null) }
        catch (e: YoException.State) { if (db.hasState()) throw e else null }
    }

    /** The account is full, and the watch lets none be chosen to go: its code may be good no longer once a place is
     *  free, so Try Again shows a new one. */
    private fun full(e: YoException.DeviceLimit) {
        pendingBundle = null
        mutable.update { it.copy(screen = WatchScreen.Link(LinkStep.Error(errorText(e), retryRegister = false))) }
    }

    private suspend fun attach(c: YoClient) {
        client = c
        val initialFriends = withContext(Dispatchers.IO) {
            // An account with a vault: keep up with it at each start, as the phone does (a newer vault key, the
            // synced state sealed under it).
            if (c.hasVault()) runCatching { c.vaultSync() }.onFailure { Log.w(TAG, "vault sync: $it") }
            val saved = runCatching { c.savedEvents() }.getOrDefault(emptyList())
            if (saved.isNotEmpty()) runCatching { absorb(c, saved) }
            runCatching { loadFriends(c) }.getOrNull()
        }
        mutable.update { it.copy(screen = WatchScreen.Friends, friends = initialFriends ?: it.friends) }
        askNames(c)
        startSyncIfReady()
        // Not in the vault, or not yet: linked with the answer lost, or the account got one since. One request a start,
        // once the friends are shown; the key is there after one of the account's devices let this one in.
        if (!runCatching { c.hasVault() }.getOrDefault(true)) scope.launch(Dispatchers.IO) {
            runCatching { c.vaultSync() }.onFailure { Log.w(TAG, "vault sync: $it") }
            if (c === client && c.hasVault()) runCatching { loadFriends(c) }.onSuccess { friends -> mutable.update { it.copy(friends = friends) } }
        }
    }

    fun startLink() {
        linkJob?.cancel()
        pendingBundle = null
        mutable.update { it.copy(screen = WatchScreen.Link(LinkStep.Starting)) }
        linkJob = scope.launch {
            try {
                val request = withContext(Dispatchers.IO) { linkStart(transport) }
                if (BuildConfig.DEBUG) Log.i(TAG, "link " + request.text)
                val until = SystemClock.elapsedRealtime() + 600_000L
                mutable.update { it.copy(screen = WatchScreen.Link(LinkStep.Waiting(request.text, until))) }
                while (SystemClock.elapsedRealtime() < until) {
                    val linked = try {
                        withContext(Dispatchers.IO) { linkWait(transport, request, 25uL) }
                    } catch (_: YoException.Network) {
                        delay(1_000L)
                        continue
                    }
                    if (linked != null) {
                        pendingBundle = linked
                        registerBundle()
                        return@launch
                    }
                }
                expireLink()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                val waiting = (mutable.value.screen as? WatchScreen.Link)?.step is LinkStep.Waiting
                val message = if (waiting && e is YoException.Refused && e.status.toInt() == 404) {
                    "Link expired"
                } else {
                    errorText(e)
                }
                mutable.update { it.copy(screen = WatchScreen.Link(LinkStep.Error(message, retryRegister = false))) }
            }
        }
    }

    fun expireLink() {
        linkJob?.cancel()
        pendingBundle = null
        mutable.update { it.copy(screen = WatchScreen.Link(LinkStep.Error("Link expired", retryRegister = false))) }
    }

    fun retryLink() {
        val step = (mutable.value.screen as? WatchScreen.Link)?.step as? LinkStep.Error ?: return
        if (step.retryRegister && pendingBundle != null) {
            linkJob?.cancel()
            linkJob = scope.launch { registerBundle() }
        } else {
            startLink()
        }
    }

    private suspend fun registerBundle() {
        val linked = pendingBundle ?: return
        mutable.update { it.copy(screen = WatchScreen.Link(LinkStep.Registering)) }
        try {
            val c = withContext(Dispatchers.IO) {
                val key = vault.secret("state-key")
                val db = coreState.database(key)
                // A retry after a registration that was saved but not answered goes on with it (the core): v2's admit
                // token is good once, and the vault key comes only to a device that offered its mailbox.
                val registered = if (linked.vault != null) {
                    // Link v2 into an account with a vault: no keychain door on the watch. The watch holds the vault
                    // key like any linked device, so its state has the vault's contents, the recovery key among
                    // them: a watch that may not have them needs another kind of device (owner decision, #31).
                    YoClient.registerLinkedDb(transport, db, key, null, linked, 0u, "")
                } else {
                    YoClient.registerUsernameDb(
                        transport, db, key, null,
                        linked.username, linked.accountSecret, null, linked.legacyStorageKey,
                        null, 0u, "", null,
                    )
                }
                pin(registered)
                registered
            }
            pendingBundle = null
            attach(c)
        } catch (e: CancellationException) {
            throw e
        } catch (e: YoException.DeviceLimit) {
            full(e)
        } catch (e: Exception) {
            mutable.update { it.copy(screen = WatchScreen.Link(LinkStep.Error(errorText(e), retryRegister = true))) }
        }
    }

    fun sendYo(friend: WatchFriend) {
        val c = client ?: return
        scope.launch(Dispatchers.IO) {
            val lock = synchronized(sendLocks) { sendLocks.getOrPut(friend.user) { Mutex() } }
            lock.withLock {
                if (c !== client) return@withLock
                try {
                    val events = c.send(sendTarget(friend.user), MessageKind.Yo)
                    if (events.isNotEmpty()) try { absorb(c, events) } catch (_: YoException.State) {}
                    // The core keeps what the hub did not take (its limit, a request past its bucket): sync sends it.
                    val waits = c.waitingUnheld() > 0u || c.requestHeld(friend.user)
                    flashStatus(friend.user, if (waits) productText(ProductText.WAITING_TO_SEND, ProductLanguage.ENGLISH) else "Sent Yo!")
                } catch (e: CancellationException) {
                    throw e
                } catch (_: YoException.Replaced) {
                    handleReplaced(c)
                } catch (e: Exception) {
                    // It waits for their new key or their update: said so, as on the phone.
                    val wait = (e as? YoException)?.let(::productWaitOf)
                    flashStatus(friend.user, wait?.let { productText(it.short, ProductLanguage.ENGLISH) } ?: "Not Sent")
                }
            }
        }
    }

    private fun flashStatus(user: String, text: String) {
        scope.launch {
            statusJobs[user]?.cancel()
            mutable.update { it.copy(rowStatus = it.rowStatus + (user to text)) }
            statusJobs[user] = scope.launch {
                delay(2_000L)
                mutable.update { it.copy(rowStatus = it.rowStatus - user) }
            }
        }
    }

    private fun startSyncIfReady() {
        if (!resumed || client == null || syncJob?.isActive == true) return
        syncJob = scope.launch(Dispatchers.IO) {
            var pause = 1_000L
            while (isActive && resumed) {
                val c = client ?: break
                try {
                    syncMutex.withLock {
                        if (!isActive || !resumed || c !== client) return@withLock
                        val saved = c.savedEvents()
                        if (saved.isNotEmpty()) absorb(c, saved)
                        ackMedia(c)
                        val events = c.sync(25uL)
                        withContext(NonCancellable) {
                            if (c === client) {
                                if (events.isNotEmpty()) absorb(c, events) else refreshFriends(c)
                            }
                        }
                    }
                    pause = 1_000L
                } catch (e: CancellationException) {
                    throw e
                } catch (_: YoException.Replaced) {
                    withContext(NonCancellable) { handleReplaced(c) }
                    break
                } catch (e: Exception) {
                    if (BuildConfig.DEBUG) Log.w(TAG, "sync: $e")
                    delay(pause)
                    pause = (pause * 2).coerceAtMost(30_000L)
                }
            }
        }
    }

    /** Photos and videos to acknowledge at the hub (`absorb`): kept while it fails (no connection, the hub busy) and
     *  tried again at each sync; given up when the hub refuses it for good. Not saved: one left at an end of the app
     *  goes with its time at the hub. */
    private val mediaAcks = LinkedHashSet<List<Byte>>()

    private fun ackMedia(c: YoClient) {
        for (id in synchronized(mediaAcks) { mediaAcks.toList() }) {
            val done = try {
                c.ackMedia(id.toByteArray()); true
            } catch (e: YoException) {
                !uniffi.yo.retryLater(e)
            } catch (_: Exception) {
                false
            }
            if (!done) return
            synchronized(mediaAcks) { mediaAcks -= id }
        }
    }

    private fun absorb(c: YoClient, events: List<YoEvent>) {
        if (events.isEmpty()) return
        val profiles = events.filterIsInstance<YoEvent.Profile>().associate { it.user to it.name }
        val refreshed = loadFriends(c)
        val byUser = refreshed.associateBy { it.user }
        val seenContacts = HashMap<String, YoContact?>()
        var receivedFrom: String? = null
        for (event in events) {
            val sender = when (event) {
                is YoEvent.Message -> event.user
                is YoEvent.GroupMessage -> event.user
                else -> null
            } ?: continue
            val contact = if (sender in seenContacts) {
                seenContacts[sender]
            } else {
                c.contact(sender).also { seenContacts[sender] = it }
            }
            if (contact?.blocked == true) continue
            receivedFrom = profiles[sender]?.takeIf { it.isNotBlank() }
                ?: byUser[sender]?.name?.takeIf { it.isNotBlank() }
                ?: contact?.name?.takeIf { it.isNotBlank() }
                ?: contact?.handles?.firstOrNull()?.takeIf { it.isNotBlank() }
                ?: UNNAMED
        }
        c.acknowledge(events)
        // Photos and videos: this watch never shows them, so its fetch of each is done at once at the hub, else every
        // one to an account with a watch stayed there until its time ran out (a 1:1 one waits for each device).
        for (event in events) {
            val kind = when (event) {
                is YoEvent.Message -> event.kind
                is YoEvent.GroupMessage -> event.kind
                else -> null
            }
            val media = when (kind) {
                is MessageKind.Photo -> kind.media
                is MessageKind.Video -> kind.media
                else -> null
            } ?: continue
            synchronized(mediaAcks) { mediaAcks += media.id.toList() }
        }
        ackMedia(c)
        mutable.update { state ->
            state.copy(
                friends = refreshed,
                lastYoFrom = receivedFrom ?: state.lastYoFrom,
            )
        }
        askNames(c)
        if (receivedFrom != null) vibrate()
    }

    private val askedNames = mutableSetOf<String>()

    /** Kept without a name by a device of before, and nothing here knows it: the hub is asked, once a start (as the
     *  phones), and the name kept for every device. */
    private fun askNames(c: YoClient) {
        val due = synchronized(askedNames) {
            state.value.friends.filter { it.name == UNNAMED && askedNames.add(it.user) }
        }
        if (due.isEmpty()) return
        scope.launch(Dispatchers.IO) {
            var found = false
            for (friend in due) runCatching {
                val name = c.whois(friend.user)?.username?.takeIf { it.isNotBlank() } ?: return@runCatching
                c.setFriend(friend.user, name, friend.color?.toUByte())
                found = true
            }
            if (!found) return@launch
            runCatching { c.writeStorage() }
            if (c === client) runCatching { refreshFriends(c) }
        }
    }

    private fun refreshFriends(c: YoClient) {
        val refreshed = loadFriends(c)
        mutable.update { if (it.friends == refreshed) it else it.copy(friends = refreshed) }
        askNames(c)
    }

    private fun loadFriends(c: YoClient): List<WatchFriend> {
        // A page at a time from the core (never its whole list in one answer).
        val stored = allFriends(c).associateBy { it.user }
        val contacts = allContacts(c)
        val result = LinkedHashMap<String, WatchFriend>()
        for (contact in contacts) {
            if (contact.blocked || contact.gone) continue
            val kept = stored[contact.user]
            if (kept?.blocked == true) continue
            val name = kept?.name?.takeIf { it.isNotBlank() }
                ?: contact.name?.takeIf { it.isNotBlank() }
                ?: contact.handles.firstOrNull()?.takeIf { it.isNotBlank() }
                ?: UNNAMED
            result[contact.user] = WatchFriend(contact.user, name, kept?.color?.toInt(), contact.bot)
        }
        for (kept in stored.values) {
            if (kept.blocked || kept.user in result) continue
            val name = kept.name?.takeIf { it.isNotBlank() } ?: UNNAMED
            result[kept.user] = WatchFriend(kept.user, name, kept.color?.toInt(), kept.bot)
        }
        return result.values.sortedBy { it.name.lowercase() }
    }

    /** The account took this watch out (another device replaced it): its state goes, and it links anew. Only for
     *  the client that failed, once: a late answer of an old client leaves a newer one alone. */
    private suspend fun handleReplaced(failed: YoClient) = replacing.withLock {
        if (client !== failed) return@withLock
        val old = failed
        client = null
        withContext(Dispatchers.Main.immediate) {
            syncJob?.cancel()
            syncJob = null
        }
        withContext(Dispatchers.IO) {
            runCatching { old.shutdown() }
            runCatching { coreState.delete(vault.read("state-key")) }
            runCatching { vault.clear() }
        }
        withContext(Dispatchers.Main.immediate) {
            mutable.update { WatchState(screen = WatchScreen.Link(LinkStep.Starting)) }
            startLink()
        }
    }

    private fun pin(c: YoClient) {
        // A debug build against a local test hub (-PyoWearHub) takes that hub's pins from adb settings.
        if (readDebugSetting("yo_trust_roots") != null) {
            val trustRoots = readDebugList("yo_trust_roots").map(::decodeUrl)
            val zkParams = readDebugSetting("yo_zk_params")?.let(::decodeUrl)
            if (trustRoots.isNotEmpty()) c.setTrustRoots(trustRoots)
            if (zkParams != null) c.setZkParams(zkParams)
        } else {
            c.setTrustRoots(Hub.roots.map(::decodeUrl))
            c.setZkParams(decodeUrl(Hub.groupParams))
        }
    }

    private fun readDebugSetting(name: String): String? {
        if (!BuildConfig.DEBUG) return null
        return runCatching {
            Settings.Global.getString(context.contentResolver, name)?.trim()?.takeIf { it.isNotEmpty() && it != "null" }
        }.getOrNull()
    }

    private fun readDebugList(name: String): List<String> =
        readDebugSetting(name)?.split(',')?.map { it.trim() }?.filter { it.isNotEmpty() }.orEmpty()

    private fun vibrate() {
        runCatching {
            val vibrator = context.getSystemService(VibratorManager::class.java)?.defaultVibrator ?: return
            vibrator.vibrate(VibrationEffect.createOneShot(100L, VibrationEffect.DEFAULT_AMPLITUDE))
        }
    }

    private fun errorText(e: Exception): String = when (e) {
        is YoException.Network -> "Can't reach Yo"
        is YoException.Refused -> if (e.status.toInt().let { it == 429 || it >= 500 }) "Can't reach Yo" else "Refused (${e.status})"
        is YoException.State -> "Account unavailable"
        // Fewer than 16 listed: the hub gives the place of a removed one again only after ten minutes (as the phones say).
        is YoException.DeviceLimit -> if (e.devices.size < 16) {
            "The place of a device you removed is free after 10 minutes. Try again then."
        } else {
            "Your account has 16 devices. Remove one on your phone, then try again."
        }
        else -> e.message?.takeIf { it.isNotBlank() } ?: "Something went wrong"
    }

    companion object {
        @Volatile private var instance: WatchSession? = null

        fun get(context: Context): WatchSession =
            instance ?: synchronized(this) {
                instance ?: WatchSession(context.applicationContext).also { instance = it }
            }

        private fun decodeUrl(text: String): ByteArray =
            Base64.decode(text, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    }
}

class MainActivity : ComponentActivity() {
    private lateinit var session: WatchSession

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        session = WatchSession.get(this)
        session.start()
        setContent {
            MaterialTheme {
                val state by session.state.collectAsState()
                val keepScreenOn = (state.screen as? WatchScreen.Link)?.step is LinkStep.Waiting
                DisposableEffect(keepScreenOn) {
                    if (keepScreenOn) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    onDispose { window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) }
                }
                when (val screen = state.screen) {
                    WatchScreen.Loading -> LoadingScreen()
                    is WatchScreen.Link -> LinkWatchScreen(
                        step = screen.step,
                        onExpire = session::expireLink,
                        onRetry = session::retryLink,
                    )
                    WatchScreen.Friends -> FriendsScreen(
                        friends = state.friends,
                        rowStatus = state.rowStatus,
                        lastYoFrom = state.lastYoFrom,
                        onSend = session::sendYo,
                    )
                    is WatchScreen.Error -> ErrorScreen(
                        message = screen.message,
                        onRetry = session::retryStartup,
                    )
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        session.onResume()
    }

    override fun onPause() {
        session.onPause()
        super.onPause()
    }
}

@Composable
private fun LoadingScreen() {
    Box(
        modifier = Modifier.fillMaxSize().background(Color.Black),
        contentAlignment = Alignment.Center,
    ) {
        Text("Yo", fontSize = 20.sp, fontWeight = FontWeight.Bold, color = Amethyst)
    }
}

@Composable
private fun ErrorScreen(message: String, onRetry: () -> Unit) {
    Box(
        modifier = Modifier.fillMaxSize().background(Color.Black).padding(20.dp),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(message, color = Color.White, fontSize = 12.sp, textAlign = TextAlign.Center)
            Button(
                onClick = onRetry,
                colors = ButtonDefaults.buttonColors(containerColor = Amethyst, contentColor = Color.White),
                label = { Text("Try Again") },
            )
        }
    }
}

@Composable
private fun LinkWatchScreen(step: LinkStep, onExpire: () -> Unit, onRetry: () -> Unit) {
    val round = LocalConfiguration.current.isScreenRound
    BoxWithConstraints(modifier = Modifier.fillMaxSize().background(Color.Black)) {
        val side = minOf(maxWidth, maxHeight)
        // Inscribed square of a round watch face: side / sqrt(2), inset by (1 - 1/sqrt(2)) / 2.
        val inset = if (round) side * 0.1464f else 12.dp
        val inscribed = side - inset * 2
        when (step) {
            LinkStep.Starting -> Box(Modifier.fillMaxSize().padding(inset), contentAlignment = Alignment.Center) {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text("Link This Watch", color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.Bold)
                    Text("Starting…", color = Color.LightGray, fontSize = 12.sp)
                }
            }
            is LinkStep.Waiting -> {
                var seconds by remember(step) { mutableLongStateOf(600L) }
                LaunchedEffect(step) {
                    while (true) {
                        seconds = (step.deadline - SystemClock.elapsedRealtime() + 999L) / 1000L
                        if (seconds <= 0L) {
                            onExpire()
                            break
                        }
                        delay(500L)
                    }
                }
                // A square face: a smaller code, so the instructions fit below it without scrolling.
                val qrSide = inscribed * (if (round) 0.64f else 0.52f)
                Column(
                    modifier = Modifier
                        .fillMaxSize()
                        .verticalScroll(rememberScrollState())
                        // A square face: room below the last line too.
                        .padding(start = inset, end = inset, top = inset * 0.8f, bottom = if (round) inset * 0.8f else 16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterVertically),
                ) {
                    Text(
                        text = "Link This Watch",
                        color = Color.White,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Bold,
                        textAlign = TextAlign.Center,
                    )
                    WatchQr(text = step.text, modifier = Modifier.size(qrSide))
                    Text(
                        text = "%d:%02d".format(seconds / 60L, seconds % 60L),
                        color = Color.LightGray,
                        fontSize = 11.sp,
                        textAlign = TextAlign.Center,
                    )
                    Text(
                        text = "Scan with Yo on your phone: Settings › Devices › Add Device",
                        color = Color.LightGray,
                        fontSize = 10.sp,
                        lineHeight = 12.sp,
                        textAlign = TextAlign.Center,
                    )
                }
            }
            LinkStep.Registering -> Box(Modifier.fillMaxSize().padding(inset), contentAlignment = Alignment.Center) {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text("Linking…", color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.Bold)
                    Text("Getting your account…", color = Color.LightGray, fontSize = 11.sp, textAlign = TextAlign.Center)
                }
            }
            is LinkStep.Error -> Box(Modifier.fillMaxSize().padding(inset), contentAlignment = Alignment.Center) {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(step.message, color = Color.White, fontSize = 12.sp, textAlign = TextAlign.Center)
                    Button(
                        onClick = onRetry,
                        colors = ButtonDefaults.buttonColors(containerColor = Amethyst, contentColor = Color.White),
                        label = { Text("Try Again") },
                    )
                }
            }
        }
    }
}

@Composable
private fun FriendsScreen(
    friends: List<WatchFriend>,
    rowStatus: Map<String, String>,
    lastYoFrom: String?,
    onSend: (WatchFriend) -> Unit,
) {
    val listState = rememberScalingLazyListState()
    AppScaffold {
        // The scaffold's padding keeps the first row clear of the time (a square face has no curve to scale it away).
        ScreenScaffold(scrollState = listState) { contentPadding ->
            ScalingLazyColumn(
                modifier = Modifier.fillMaxSize(),
                state = listState,
                contentPadding = contentPadding,
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                if (lastYoFrom != null) {
                    item(key = "last-yo") {
                        Text(
                            text = "Yo from $lastYoFrom",
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 8.dp, vertical = 4.dp),
                            color = Amethyst,
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Bold,
                            textAlign = TextAlign.Center,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                if (friends.isEmpty()) {
                    item(key = "empty") {
                        Text(
                            text = "No friends yet",
                            color = Color.LightGray,
                            fontSize = 13.sp,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.padding(12.dp),
                        )
                    }
                } else {
                    itemsIndexed(friends, key = { _, friend -> friend.user }) { index, friend ->
                        val status = rowStatus[friend.user]
                        // A friend's own colour, else the list's (as the phone's rows): never one block of the same.
                        val background = RowColors[Math.floorMod(friend.color ?: index, RowColors.size)]
                        Button(
                            onClick = { onSend(friend) },
                            modifier = Modifier.fillMaxWidth(),
                            colors = ButtonDefaults.buttonColors(
                                containerColor = background,
                                contentColor = Color.White,
                                secondaryContentColor = Color.White,
                            ),
                            label = {
                                Text(
                                    text = friend.title,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            },
                            secondaryLabel = if (status != null) {
                                {
                                    Text(
                                        text = status,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            } else null,
                        )
                    }
                }
                item(key = "spacer") { Spacer(Modifier.height(8.dp)) }
            }
        }
    }
}

private fun qrBitmap(text: String, side: Int = 512): Bitmap {
    val matrix = QRCodeWriter().encode(
        text,
        BarcodeFormat.QR_CODE,
        side,
        side,
        mapOf(
            EncodeHintType.CHARACTER_SET to "ISO-8859-1",
            EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M,
            EncodeHintType.MARGIN to 2,
        ),
    )
    val pixels = IntArray(side * side) { i ->
        if (matrix[i % side, i / side]) android.graphics.Color.BLACK else android.graphics.Color.WHITE
    }
    return Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888).apply {
        setPixels(pixels, 0, side, 0, 0, side, side)
    }
}

@Composable
private fun WatchQr(text: String, modifier: Modifier = Modifier) {
    val bitmap by produceState<Bitmap?>(null, text) {
        value = withContext(Dispatchers.IO) { qrBitmap(text) }
    }
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(6.dp))
            .background(Color.White)
            .padding(6.dp),
        contentAlignment = Alignment.Center,
    ) {
        bitmap?.let {
            Image(
                bitmap = it.asImageBitmap(),
                contentDescription = "Link QR code",
                modifier = Modifier.fillMaxSize(),
                filterQuality = FilterQuality.None,
            )
        }
    }
}
