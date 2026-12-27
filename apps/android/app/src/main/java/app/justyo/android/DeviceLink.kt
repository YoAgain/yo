package app.justyo.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.*
import uniffi.yo.*

internal sealed interface LinkScreen {
    data object Starting : LinkScreen
    class Waiting(val text: String, val deadline: Long) : LinkScreen
    data object Registering : LinkScreen
    class Retry(val message: String) : LinkScreen
    class Failed(val message: String) : LinkScreen
}

/** The view model keeps the one-time request and any received bundle across rotation, only in memory. */
internal class DeviceLink(private val scope: CoroutineScope, private val repo: Repository, private val context: Context) {
    var screen by mutableStateOf<LinkScreen?>(null)
        private set
    /** Cancel tapped while it registers: the page goes once what is out at the hub is answered. */
    var closing by mutableStateOf(false)
        private set
    private var job: Job? = null
    private var bundle: YoLinked? = null

    fun close() {
        if (screen is LinkScreen.Registering) {
            closing = true
            repo.cancelSignIn()
            return
        }
        // Its registration, saved as its answer was lost: not finished by itself later.
        if (screen is LinkScreen.Retry) repo.cancelRegistration()
        job?.cancel()
        screen = null
        bundle = null
    }

    fun expire() {
        job?.cancel()
        bundle = null
        screen = LinkScreen.Failed(context.getString(R.string.md_expired))
    }

    fun start() {
        if (screen != null && screen !is LinkScreen.Failed) return
        job?.cancel()
        bundle = null
        repo.clearError()
        screen = LinkScreen.Starting
        job = scope.launch {
            try {
                val request = withContext(Dispatchers.IO) { linkStart(repo.transport) }
                val until = SystemClock.elapsedRealtime() + 600_000L
                screen = LinkScreen.Waiting(request.text, until)
                while (SystemClock.elapsedRealtime() < until) {
                    val linked = try { withContext(Dispatchers.IO) { linkWait(repo.transport, request, 25uL) } }
                    catch (_: YoException.Network) { delay(1_000); continue }
                    if (linked != null) {
                        bundle = linked
                        register()
                        return@launch
                    }
                }
                expire()
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                currentCoroutineContext().ensureActive()
                val waiting = screen is LinkScreen.Waiting
                if (!waiting && e is YoException.Refused && e.status.toInt() == 404) repo.disableDeviceLinks()
                val message = if (waiting && e is YoException.Refused && e.status.toInt() == 404)
                    context.getString(R.string.md_expired) else friendlyError(context, e)
                screen = LinkScreen.Failed(message)
            }
        }
    }

    private suspend fun register() {
        val linked = checkNotNull(bundle)
        closing = false
        screen = LinkScreen.Registering
        try {
            // To its end, also with the activity gone meanwhile: never half signed in.
            withContext(Dispatchers.IO + NonCancellable) { repo.link(linked, null) }
            bundle = null
            screen = null
        } catch (e: CancellationException) {
            bundle = null
            screen = null
            throw e
        } catch (e: Exception) {
            if (repo.signInCancelled) {
                bundle = null
                screen = null
            } else if (repo.state.value.username == null) {
                // A code opens no vault by itself: one goes on the other device, or by passkey or recovery key (`throughDoor`).
                if (e is YoException.DeviceLimit) {
                    bundle = null
                    screen = LinkScreen.Failed(context.getString(deviceLimitText(e.devices.size)))
                } else {
                    screen = LinkScreen.Retry(friendlyError(context, e))
                }
            } else {
                bundle = null
                screen = null
                repo.command { throw e }
            }
        }
    }

    fun retry() {
        if (screen is LinkScreen.Retry) job = scope.launch { register() }
    }
}

internal const val MOST_DEVICES = 16

/** Before a new device is let in: the devices one of which has to go for it, the longest unused first, never this one
 *  ([mine]); null while there is room. */
internal fun devicesToChoose(devices: List<YoDevice>, mine: UByte): List<YoDevice>? =
    if (devices.size < MOST_DEVICES) null else devices.filter { it.number != mine }.sortedBy { it.lastSeenMs }

/** Lets the new device in, on a full account in place of [replacing]. That one goes only once the hub said the code still
 *  takes an answer ([check]), and [freed] notes it at once: whatever happens then, the next try takes no second one.
 *  False: the code is over (expired or used). */
internal suspend fun linkedMakingRoom(replacing: UByte?, check: suspend () -> Unit, remove: suspend (UByte) -> Unit,
    freed: () -> Unit, approve: suspend () -> Unit): Boolean {
    if (replacing != null) {
        if (!codeTaken(check)) return false
        remove(replacing)
        freed()
    }
    return codeTaken(approve)
}

/** False where the hub says the code is over (404 or 409). */
private suspend fun codeTaken(ask: suspend () -> Unit): Boolean = try { ask(); true }
    catch (e: YoException.Refused) { if (e.status.toInt() == 404 || e.status.toInt() == 409) false else throw e }

/** A sign-in through the vault's door, again in place of a device the person [chosen] while the account is full: the hub
 *  tells its devices only once the door opened. [chooses] false (the phone's own cloud copy): it ends there. */
internal suspend fun <T> throughDoor(chooses: Boolean, chosen: suspend (YoException.DeviceLimit) -> UByte,
    signIn: suspend (UByte?) -> T): T {
    var number: UByte? = null
    while (true) {
        val limit = try { return signIn(number) } catch (full: YoException.DeviceLimit) { full }
        if (!chooses) throw limit
        number = chosen(limit)
    }
}

/** Full with fewer than 16 devices: the hub gives the place of a removed one again only after ten minutes. */
internal fun deviceLimitText(devices: Int) = if (devices < MOST_DEVICES) R.string.md_limit_wait else R.string.md_limit_remove_other

/** The same on the page where one can be chosen to go. */
internal fun replaceDeviceText(devices: Int) = if (devices < MOST_DEVICES) R.string.md_limit_wait_or_choose else R.string.md_limit_message

/** When the hub is asked whether the approved device joined (ms between): soon at first, then as long as a code is good. */
internal fun joinPauses(): List<Long> = List(20) { 3_000L } + List(36) { 15_000L }

@Composable internal fun LinkDevicePage(flow: DeviceLink, page: LinkScreen) {
    val context = LocalContext.current
    val colors = ButtonDefaults.buttonColors(containerColor = Color.White, contentColor = Color.Black)
    val canClose = page != LinkScreen.Registering || !flow.closing
    BackHandler { if (canClose) flow.close() }
    Column(Modifier.fillMaxSize().safeDrawingPadding().verticalScroll(rememberScrollState()).padding(24.dp),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically)) {
        when (page) {
            LinkScreen.Starting -> CircularProgressIndicator(color = Color.White)
            is LinkScreen.Waiting -> {
                var showText by remember { mutableStateOf(false) }
                var seconds by remember(page) { mutableLongStateOf(600L) }
                LaunchedEffect(page) {
                    while (true) {
                        seconds = (page.deadline - SystemClock.elapsedRealtime() + 999L) / 1000L
                        if (seconds <= 0) { if (flow.screen === page) flow.expire(); break }
                        delay(500)
                    }
                }
                Text(stringResource(R.string.md_link_this), style = MaterialTheme.typography.headlineMedium)
                Text(stringResource(R.string.md_instructions), textAlign = TextAlign.Center)
                Qr(page.text, Modifier.fillMaxWidth().aspectRatio(1f))
                CircularProgressIndicator(color = Color.White)
                Text(stringResource(R.string.md_waiting, seconds / 60, seconds % 60), textAlign = TextAlign.Center)
                if (showText) {
                    Text(stringResource(R.string.md_computer_code), textAlign = TextAlign.Center)
                    Text(page.text, fontFamily = FontFamily.Monospace)
                }
                val copyLabel = stringResource(R.string.md_copy_code)
                Button(onClick = {
                    if (!showText) showText = true else context.getSystemService(ClipboardManager::class.java)
                        .setPrimaryClip(ClipData.newPlainText(copyLabel, page.text))
                }, colors = colors) { Text(stringResource(if (showText) R.string.md_copy_code else R.string.md_show_code)) }
            }
            LinkScreen.Registering -> {
                CircularProgressIndicator(color = Color.White)
                Text(stringResource(R.string.md_linking), style = MaterialTheme.typography.headlineMedium)
                Text(stringResource(R.string.md_getting_account))
            }
            is LinkScreen.Retry -> {
                Text(page.message)
                Button(onClick = flow::retry, colors = colors) { Text(stringResource(R.string.retry)) }
            }
            is LinkScreen.Failed -> {
                Text(page.message, textAlign = TextAlign.Center)
                Button(onClick = flow::start, colors = colors) { Text(stringResource(R.string.md_try_again)) }
            }
        }
        if (canClose) Button(onClick = flow::close, colors = colors) { Text(stringResource(R.string.ui_cancel)) }
    }
}
