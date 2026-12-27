package app.justyo.android

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.core.net.toUri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import android.app.Application
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.Job
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

class YoViewModel(application: Application) : AndroidViewModel(application) {
    val repository = application.repository
    internal val deviceLink = DeviceLink(viewModelScope, repository, application)
    val shares = MutableStateFlow<List<Uri>>(emptyList())
    private val shareSending = kotlinx.coroutines.sync.Mutex()
    /** Which of [shares] went to whom ([given]): each once to a name, however often it is tapped. */
    private val sharedTo: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    val importingShares=MutableStateFlow(false)
    val notificationsEnabled=MutableStateFlow(false)
    var deniedThisLaunch by mutableStateOf(false)
        private set
    fun refreshNotifications() {
        notificationsEnabled.value = getApplication<Application>()
            .getSystemService(android.app.NotificationManager::class.java).areNotificationsEnabled()
    }
    fun notificationResult(granted: Boolean) {
        if (!granted) deniedThisLaunch = true
        else Push.notificationsAllowed(getApplication())
        refreshNotifications()
    }
    @Volatile private var shareImportVersion=0
    private var importShares: Job?=null
    init {
        repository.crashes.install()
        viewModelScope.launch(Dispatchers.IO) {
            repository.state.first { !it.loading }
            if(importShares==null) runCatching { repository.pendingShares.dropGiven(); repository.pendingShares.items() }.getOrNull()?.let { shares.value=it }
        }
    }
    /** yo://camera: the list opens in camera mode (as iOS's Yo Camera). */
    val openCamera = MutableStateFlow(false)
    fun intent(intent: Intent) {
        if (intent.getBooleanExtra(StuckOffline.OPENED_BY_NOTIFICATION, false)) repository.stuck.tapped()
        if (intent.action == ACTION_SEND_YO || intent.action == YoBackReceiver.ACTION) {
            if (intent.component?.className != SHORTCUT_ACTIVITY) return
            repository.command {
                val loaded = state.first { !it.loading }
                if (intent.action == YoBackReceiver.ACTION) sendWidgetYo(null, null, latest = true)
                else loaded.friends.firstOrNull { it.key == intent.getStringExtra("friend") && it.shortcutEligible }?.let { send(it) }
            }
            return
        }
        intent.data?.takeIf { it.scheme?.lowercase() == "yo" && it.host?.lowercase() == "camera" }?.let { openCamera.value = true }
        intent.data?.let(::connectRequest)?.let { request -> repository.command { openConnect(request) } }
        intent.data?.let { uri -> inviteOf(uri)?.let { invited -> repository.command { invite(invited) } } }
        val streams = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java))
            Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
            else -> return
        }
        val sources = buildList {
            addAll(streams)
            intent.clipData?.let { clip ->
                repeat(clip.itemCount) { index -> clip.getItemAt(index).uri?.let(::add) }
            }
            intent.data?.let(::add)
        }.filter { it.scheme == "content" }.distinct()
        if (sources.isEmpty()) return
        val resolver = getApplication<Application>().contentResolver
        val version=++shareImportVersion
        importingShares.value=true
        shares.value=emptyList();sharedTo.clear()
        importShares?.cancel()
        val target=intent.getStringExtra(Intent.EXTRA_SHORTCUT_ID)
        val made=mutableListOf<String?>();var ended=false
        importShares=viewModelScope.launch(Dispatchers.IO) {
            try {
                repository.state.first { !it.loading }
                val video = sources.firstOrNull { (resolver.getType(it) ?: intent.type)?.startsWith("video/") == true }
                val items = if (video == null) sources.take(uniffi.yo.productShareLimits().photos.toInt()) else listOf(video)
                repository.pendingShares.clear()
                val friend=target?.let { key -> repository.state.value.friends.firstOrNull { it.key==key && it.shortcutEligible } }
                // One it cannot read is said by the import.
                if(friend!=null) for(item in items) made+=try { repository.begin(friend,item,false,repository.sessionId) } catch(e: CancellationException) { throw e } catch(_: Exception) { null }
                val staged=mutableListOf<Uri>()
                eachOne(items) { staged+=repository.pendingShares.import(it, video != null) }
                if(version!=shareImportVersion) return@launch
                shares.value=staged
                importingShares.value=false
                if(friend!=null) stage(friend,staged,last=true,made=made.toList()).also { repository.media.awaits(it) }.join()
                ended=true
            } catch(e: CancellationException) { throw e }
            catch(e: Exception) { ended=!StorageFull.failed(e); if(version==shareImportVersion) { error(shareImportError(getApplication(),e));shares.value=runCatching { repository.pendingShares.items() }.getOrDefault(emptyList()) } }
            finally {
                if(version==shareImportVersion) importingShares.value=false
                // Queued, said or called off. Else another share came, this window went or the phone is full: they go on from their notes.
                if(made.isNotEmpty()) {
                    val ids=made.filterNotNull()
                    if(ended && !StorageFull.now || version==calledOff) repository.media.giveUp(ids)
                    else { repository.media.letGo(ids);if(!StorageFull.now) repository.command { remake() } }
                }
            }
        }.also { if(target!=null) repository.media.awaits(it) }
    }
    private var calledOff = -1
    fun cancelShares() {
        calledOff=shareImportVersion
        shareImportVersion++;importShares?.cancel();shares.value=emptyList();sharedTo.clear();importingShares.value=false
        repository.command { pendingShares.clear() }
    }

    private fun given(friend: Friend, uri: Uri) = "${friend.key} $uri"
    /** [pick] names what was picked in the library, which stays for the next name, as what was shared to Yo does (unless
     *  this is the [last], as with a name chosen in the share sheet): uploaded once for all of them. */
    fun stage(friend: Friend, uris: List<Uri>, fromCamera: Boolean = false, session: Long = repository.sessionId,
        pick: String? = null, last: Boolean = false, made: List<String?> = emptyList()): Job {
        val context=getApplication<Application>()
        return repository.command {
            val shared = uris.isNotEmpty() && uris.all { it.scheme == "yo-share" }
            var sharedVideo = false
            val queued = mutableListOf<String>()
            // One name after the other, but none waits until the one before has it.
            if (shared) shareSending.lock()
            try {
                if (shared && !pendingShares.items().containsAll(uris)) return@command
                val left = if (shared) uris.filter { given(friend, it) !in sharedTo } else uris
                if (left.isEmpty()) return@command
                click()
                if (!shared) return@command makeAndSend(friend, left, fromCamera, session, pick)
                eachOne(left) { uri ->
                    if (sessionId != session) return@eachOne
                    val prepared = pendingShares.open(uri)
                    val c = clientOf(session) ?: return@eachOne
                    queued += media.stage(c, friend.target, prepared.bytes, prepared.width, prepared.height, prepared.video,
                        prepared.duration, held = false, share = "$uri", made = made.getOrNull(uris.indexOf(uri)))
                    sharedVideo = prepared.video
                    sharedTo += given(friend, uri)
                    if (last) pendingShares.remove(uri) else pendingShares.given(uri)
                }
            } finally {
                if (shared) {
                    shareSending.unlock()
                    if (last && sessionId == session) shares.value = pendingShares.items()
                }
            }
            if (shared) {
                val sent = kotlinx.coroutines.withTimeoutOrNull(30_000) {
                    // One that waits (their new key, their update) did not go: its bar says for what.
                    queued.all { id ->
                        var went = media.went(id)
                        while (sessionId == session && went == null) { kotlinx.coroutines.delay(200); went = media.went(id) }
                        went == true
                    } && sessionId == session
                } == true
                if (sent && queued.isNotEmpty()) {
                    reportShortcutUsed(context, friend)
                    val sign = if (sharedVideo) "🎥" else "📷"
                    val name = friend.title
                    kotlinx.coroutines.withContext(Dispatchers.Main) {
                        android.widget.Toast.makeText(context, context.getString(R.string.share_confirmation, sign, name),
                            android.widget.Toast.LENGTH_SHORT).show()
                    }
                }
            }
        }
    }

    /** [text] in the snackbar or the onboarding note: thrown inside a command, which says what failed. `kotlin.error`:
     *  a plain `error(text)` here was this method itself (the outer receiver's member wins over the library function),
     *  so every call (a passkey prompt cancelled, a share that could not be read) started a command that started the
     *  next, without end: three cores busy for as long as the process lived, also cached in the background. */
    fun error(text: String) { repository.command { kotlin.error(text) } }

}
class MainActivity : ComponentActivity() {
    private val model: YoViewModel by viewModels()
    private var perf: PerfProbe? = null
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge(
            statusBarStyle = androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT),
            navigationBarStyle = androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT),
        )
        if((BuildConfig.DEBUG || BuildConfig.APPLICATION_ID.endsWith(".soak")) && intent.getBooleanExtra("yo_perf",false)) { perf=PerfProbe(window); Lat.on=true }
        if(savedInstanceState==null) { sitePage(intent); model.intent(intent) }
        setContent { YoTheme { YoRoot(model) } }
    }
    override fun onDestroy() { perf?.close(); super.onDestroy() }
    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); setIntent(intent); sitePage(intent); model.intent(intent) }
    /** justyo.co/privacy and the other site pages: shown in the browser, at their /p/ address (sitePageLink). */
    private fun sitePage(intent: Intent) {
        val uri = intent.data?.takeIf { intent.action == Intent.ACTION_VIEW && it.scheme?.lowercase() in setOf("https", "http") } ?: return
        val page = sitePageLink(uri.host, uri.path, uri.encodedFragment) ?: return
        runCatching { startActivity(Intent(Intent.ACTION_VIEW, page.toUri()).addCategory(Intent.CATEGORY_BROWSABLE)) }
    }
    override fun onResume() { super.onResume(); model.repository.resumed(true); model.refreshNotifications() }
    override fun onPause() { model.repository.resumed(false); super.onPause() }
    override fun onTopResumedActivityChanged(isTopResumedActivity: Boolean) { super.onTopResumedActivityChanged(isTopResumedActivity); model.repository.onTop(isTopResumedActivity) }
    override fun onWindowFocusChanged(hasFocus: Boolean) { super.onWindowFocusChanged(hasFocus); model.repository.onTop(hasFocus) }
    override fun onStart() { super.onStart(); model.repository.active(true) }
    override fun onStop() { model.repository.active(false); super.onStop() }
}

/** A shared item the app may not read (no grant from the sharing app, or gone): the platform's text names the URI. */
internal fun unreadableShare(e: Exception) = e is SecurityException || e is java.io.FileNotFoundException

/** [work] for each of [items]: one that fails holds none of the others back, and the first failure is told at the end. */
internal suspend fun <T> eachOne(items: List<T>, work: suspend (T) -> Unit) {
    var failure: Exception? = null
    for (item in items) try { work(item) } catch (e: CancellationException) { throw e } catch (e: Exception) { failure = failure ?: e }
    failure?.let { throw it }
}

/** A photo that its app or the cloud does not deliver is no connection problem of Yo: said as what it is. */
internal suspend fun openPhoto(context: android.content.Context, uri: Uri) = try { MediaFiles.photo(context, uri) }
    catch (e: CancellationException) { throw e }
    catch (e: Exception) {
        if (e is SecurityException || e is java.io.IOException) throw IllegalStateException(context.getString(R.string.ui_couldn_t_open_this_photo_or_video), e)
        throw e
    }

private fun shareImportError(context: Application, e: Exception) =
    if (unreadableShare(e)) context.getString(R.string.ui_couldn_t_open_this_photo_or_video) else friendlyError(context, e)
