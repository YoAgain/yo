@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)
package app.justyo.android

import android.text.format.DateUtils
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import kotlinx.coroutines.*
import uniffi.yo.*

/** Reads a v1 (`yo-link:`) or v2 (`yo-link2:`) link code via the core. */
internal fun parseLinkOffer(text: String): YoLinkOffer? = runCatching { linkOffer(text) }.getOrNull()

internal fun devicePlatform(app: String): Int = when (app.substringBefore('/').lowercase()) {
    "android" -> R.string.settings_md_android
    "ios" -> R.string.settings_md_iphone
    "watchos", "watch" -> R.string.settings_md_apple_watch
    "wearos" -> R.string.settings_md_wear_os
    "linux" -> R.string.settings_md_linux
    else -> R.string.settings_md_computer
}

private fun YoDevice.platform() = devicePlatform(app)

@Composable private fun DeviceIcon(device: YoDevice) {
    when (device.platform()) {
        R.string.settings_md_android -> Icon(Icons.Default.Smartphone, null, tint = Color(0xff2ecc71))
        R.string.settings_md_iphone -> Icon(Icons.Default.Smartphone, null, tint = Color(0xff3498db))
        R.string.settings_md_apple_watch -> Icon(Icons.Default.Watch, null, tint = Color(0xff3498db))
        R.string.settings_md_wear_os -> Icon(Icons.Default.Watch, null, tint = Color(0xff2ecc71))
        else -> Icon(Icons.Default.Laptop, null)
    }
}

/** The hub keeps last seen to the hour and writes it once a day (spec 1): only the day is told, as Signal's "Last active". */
@Composable private fun lastSeen(device: YoDevice): String {
    val at = device.lastSeenMs.toLong()
    return when {
        DateUtils.isToday(at) -> stringResource(R.string.md_active_today)
        DateUtils.isToday(at + DateUtils.DAY_IN_MILLIS) -> stringResource(R.string.md_active_yesterday)
        else -> stringResource(R.string.md_active_on, DateUtils.formatDateTime(LocalContext.current, at, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH))
    }
}

/** Whether this phone's own cloud copy is a way back: once the vault alone opens the account ([enforced]) it holds only a
 *  door, and one another device renewed since ([ownDoor] false) opens nothing. */
internal fun ownCopyOpens(backedUp: Boolean, ownDoor: Boolean, enforced: Boolean): Boolean = backedUp && (ownDoor || !enforced)

/** The ways back into the account (Oy spec 2.6) as the page shows them: each door's state and the nudge. */
internal class WaysBack(doors: List<YoVaultDoor>, status: YoBackupStatus, passkeys: Boolean = passkeysOffered(),
    backedUp: Boolean = false, ownDoor: Boolean = false, google: Boolean = !BuildConfig.FLOSS) {
    private fun door(doors: List<YoVaultDoor>, kind: Int) = doors.firstOrNull { it.kind.toInt() == kind }
    val recoveryKey = door(doors, 1)?.let { if (it.confirmed) R.string.ways_saved else R.string.ways_not_confirmed } ?: R.string.ways_off
    val passkeyCount = doors.count { it.kind.toInt() == 2 }
    /** This phone's own copy, while it opens the account (`ownCopyOpens`); none on F-Droid. */
    val googleBackup = if (!google) null else if (backedUp) R.string.ways_on else R.string.ways_off
    /** Another device's cloud copy: the vault does not say whose (an iPhone's iCloud Keychain, another Android's Google
     *  backup), nor whether it ever got there, only whether it was used. None for this phone's own door (`ownDoor`),
     *  made with the vault whether or not it is backed up. */
    val cloudBackup = door(doors, 3)?.takeIf { !ownDoor }?.let { if (it.confirmed) R.string.ways_used else R.string.ways_not_confirmed }
    val nudge = when (status) {
        // A phone that can make no passkey (F-Droid below Android 14) is told of the recovery key alone.
        YoBackupStatus.KEYCHAIN_ONLY -> if (passkeys) R.string.ways_second else R.string.ways_second_key
        YoBackupStatus.ONLY_THIS_DEVICE -> if (passkeys) R.string.ways_only_this else R.string.ways_only_this_key
        else -> null
    }
}

private fun YoDevice.title(platform: String) = name?.takeIf { it.isNotEmpty() } ?: platform

@Composable internal fun DevicesPage(repo: Repository, ownNumber: UByte?, devices: List<YoDevice>?, loadError: String?, refresh: () -> Unit, scan: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var removeError by remember { mutableStateOf<String?>(null) }
    var removing by remember { mutableStateOf<YoDevice?>(null) }
    var ways by remember { mutableStateOf<WaysBack?>(null) }
    var naming by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(devices) { ways = withContext(Dispatchers.IO) { runCatching { repo.waysBack() }.getOrNull() } }
    Section(null, null, Setting(stringResource(R.string.md_add_device), Icons.Default.QrCodeScanner, onClick = scan))
    ways?.let { w ->
        val passkeyValue = if (w.passkeyCount == 0) stringResource(R.string.ways_off) else w.passkeyCount.toString()
        Section(stringResource(R.string.ways_back), w.nudge?.let { stringResource(it) },
            Setting(stringResource(R.string.ways_recovery_key), Icons.Default.Key, value = stringResource(w.recoveryKey)),
            if (passkeysOffered() || w.passkeyCount > 0) Setting(stringResource(R.string.passkeys_title), Icons.Default.Fingerprint, value = passkeyValue) else null,
            w.cloudBackup?.let { Setting(stringResource(R.string.ways_cloud), Icons.Default.Cloud, value = stringResource(it)) },
            w.googleBackup?.let { Setting(stringResource(R.string.ways_google), Icons.Default.Cloud,
                supporting = stringResource(R.string.md_this_device), value = stringResource(it)) })
    }
    if (loadError != null) {
        Text(loadError)
        TextButton(onClick = refresh) { Text(stringResource(R.string.settings_retry)) }
    }
    if (devices == null) {
        if (loadError == null) CircularProgressIndicator()
        return
    }
    Section(stringResource(R.string.md_devices_count, devices.size), null,
        *devices.map { device ->
            val own = ownNumber == device.number
            Setting(device.title(stringResource(device.platform())), leading = { DeviceIcon(device) },
                supporting = if (own) stringResource(R.string.md_this_device) else lastSeen(device),
                trailing = if (ownNumber == null) null else if (own) {
                    if (ways == null) null else { {
                        TextButton(onClick = { naming = device.name.orEmpty() }) { Text(stringResource(R.string.ways_rename)) }
                    } }
                } else { {
                    TextButton(onClick = { removeError = null; removing = device }) { Text(stringResource(R.string.settings_remove), color = MaterialTheme.colorScheme.error) }
                } })
        }.toTypedArray())
    ServicesSection(repo)
    naming?.let { name ->
        AlertDialog(onDismissRequest = { naming = null },
            title = { Text(stringResource(R.string.ways_name_title)) },
            text = {
                Column {
                    OutlinedTextField(name, { naming = it.take(32) }, singleLine = true)
                    Text(stringResource(R.string.ways_name_message))
                }
            },
            confirmButton = { TextButton(onClick = {
                scope.launch {
                    try {
                        withContext(Dispatchers.IO) { repo.nameThisDevice(name) }
                        naming = null
                        refresh()
                    } catch (e: CancellationException) { throw e }
                    catch (e: Exception) { removeError = friendlyError(context, e); naming = null }
                }
            }) { Text(stringResource(R.string.ways_save)) } },
            dismissButton = { TextButton(onClick = { naming = null }) { Text(stringResource(R.string.settings_cancel)) } })
    }
    removing?.let { device ->
        AlertDialog(onDismissRequest = { if (!busy) removing = null },
            title = { Text(stringResource(R.string.md_remove_title, device.title(stringResource(device.platform())))) },
            text = {
                Column {
                    Text(stringResource(R.string.md_remove_message))
                    removeError?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                }
            },
            confirmButton = { TextButton(enabled = !busy, onClick = {
                busy = true
                scope.launch {
                    val origin = repo.sessions.origin
                    try {
                        withContext(Dispatchers.IO) { repo.removeDevice(device.number) }
                        removing = null
                        refresh()
                    } catch (e: CancellationException) { throw e }
                    catch (e: Exception) {
                        repo.ifReplaced(e, origin)
                        if (e is YoException.Refused && e.status.toInt() == 404) {
                            removing = null
                            refresh()
                        } else removeError = friendlyError(context, e)
                    } finally { busy = false }
                }
            }) { Text(stringResource(R.string.settings_remove), color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(enabled = !busy, onClick = { removing = null }) { Text(stringResource(R.string.settings_cancel)) } })
    }
}

/** One confirming tap before this account goes to the device that showed the code. */
@Composable internal fun LinkConfirmSheet(repo: Repository, offer: YoLinkOffer, onLinked: () -> Unit, onCancel: () -> Unit) {
    val context = LocalContext.current
    val res = LocalResources.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var dead by remember { mutableStateOf(false) }
    FittedSheet(onDismissRequest = { if (!busy) onCancel() }) {
        Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Icon(Icons.Default.Smartphone, null)
            Text(stringResource(R.string.md_confirm_title), style = MaterialTheme.typography.headlineSmall)
            Text(stringResource(R.string.md_confirm_message))
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            Row(horizontalArrangement = Arrangement.End, modifier = Modifier.fillMaxWidth()) {
                if (dead) {
                    Button(onClick = onCancel) { Text(stringResource(R.string.md_scan_again)) }
                } else {
                    TextButton(onClick = onCancel, enabled = !busy) { Text(stringResource(R.string.settings_cancel)) }
                    Button(onClick = {
                        busy = true
                        error = null
                        scope.launch {
                            val origin = repo.sessions.origin
                            try {
                                withContext(Dispatchers.IO) { repo.approveDevice(offer) }
                                repo.showDeviceBanner()
                                onLinked()
                            } catch (e: CancellationException) { throw e }
                            catch (e: Exception) {
                                repo.ifReplaced(e, origin)
                                when ((e as? YoException.Refused)?.status?.toInt()) {
                                    // The hub forgets a used code once the new device took its answer: a 404 from
                                    // then on, as an expired one.
                                    404, 409 -> { error = res.getString(R.string.md_expired_other); dead = true }
                                    else -> error = friendlyError(context, e)
                                }
                            } finally { busy = false }
                        }
                    }, enabled = !busy) { Text(stringResource(R.string.settings_link)) }
                }
            }
        }
    }
}

@Composable internal fun DeviceScanner(repo: Repository, capable: Boolean, showingCode: Boolean,
    onLinked: () -> Unit, onFriendAdded: () -> Unit) {
    var offer by remember { mutableStateOf<YoLinkOffer?>(null) }
    var friend by remember { mutableStateOf<String?>(null) }
    var paste by remember { mutableStateOf(false) }
    var input by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    val invalidCode = stringResource(R.string.md_invalid_code)
    val scope = rememberCoroutineScope()
    var checking by remember { mutableStateOf(false) }
    fun read(raw: String) {
        val text = raw.trim()
        error = null
        val parsed = parseLinkOffer(text)
        if (parsed != null) {
            // Asked of the hub once per run: a code scanned before its answer came waits for it, and holds the scanner.
            checking = true
            scope.launch {
                try { if (capable || repo.addsDevices()) offer = parsed else error = invalidCode } finally { checking = false }
            }
            return
        } else if (!isLinkCode(text)) {
            val url = if (text.startsWith("justyo.co/", ignoreCase = true)) "https://$text" else text
            friend = inviteName(url.toUri())?.takeIf(::usernameValid)
        }
        if (offer == null && friend == null) error = invalidCode
    }
    Column(Modifier.fillMaxSize().imePadding().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        // Gone while the confirmation is up, so a new code shown meanwhile is read once it closes.
        if (!paste && !showingCode && offer == null)
            QrCamera(Modifier.fillMaxWidth().weight(1f), stringResource(R.string.settings_camera_denied),
                stringResource(R.string.settings_no_camera), continuous = true) {
                if (offer == null && friend == null && !checking) read(it.text)
            }
        else Spacer(Modifier.weight(1f))
        error?.let {
            Text(it, color = MaterialTheme.colorScheme.error)
        }
        // The camera alone; a code is pasted only in a debug build (testing without a second camera).
        if (!BuildConfig.DEBUG) Unit
        else if (!paste) TextButton(onClick = { paste = true; error = null }) { Text(stringResource(R.string.md_paste_code)) }
        else {
            OutlinedTextField(input, { input = it }, singleLine = true, label = { Text(stringResource(R.string.md_paste_code)) })
            Button(onClick = { read(input) }, enabled = input.isNotBlank()) { Text(stringResource(R.string.settings_link)) }
        }
    }
    offer?.let { pending ->
        LinkConfirmSheet(repo, pending, onLinked = { offer = null; onLinked() }, onCancel = { offer = null })
    }
    friend?.let { name ->
        AlertDialog(onDismissRequest = { friend = null },
            title = { Text(stringResource(R.string.md_add_title, name.uppercase())) },
            text = { Text(stringResource(R.string.md_add_message, name)) },
            confirmButton = { TextButton(onClick = {
                friend = null
                onFriendAdded()
                repo.command { add(name) }
            }) { Text(stringResource(R.string.md_add)) } },
            dismissButton = { TextButton(onClick = { friend = null }) { Text(stringResource(R.string.settings_cancel)) } })
    }
}

// settings-l10n: off (a new device linking past the limit: the core, English)
@Composable internal fun ReplaceDevice(request: Repository.Replacement) = English {
    var picked by remember(request) { mutableStateOf<UByte?>(null) }
    androidx.compose.ui.window.Dialog(onDismissRequest = { request.choice.complete(null) },
        properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = Amethyst, contentColor = Color.White) {
            Column(Modifier.fillMaxSize().safeDrawingPadding().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(pluralStringResource(R.plurals.md_limit, request.devices.size, request.devices.size), style = MaterialTheme.typography.headlineMedium)
                Text(stringResource(replaceDeviceText(request.devices.size)))
                Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).selectableGroup()) {
                    request.devices.forEach { device ->
                        val selected = picked == device.number
                        ListItem(selected = selected, onClick = { picked = device.number },
                            supportingContent = { Text(lastSeen(device)) }, leadingContent = { DeviceIcon(device) },
                            trailingContent = { RadioButton(selected, onClick = null) }) { Text(device.title(stringResource(device.platform()))) }
                    }
                }
                Button(onClick = { picked?.let { request.choice.complete(it) } }, enabled = picked != null,
                    colors = ButtonDefaults.buttonColors(containerColor = Color.White, contentColor = Color.Black)) {
                    Text(stringResource(R.string.md_replace))
                }
                TextButton(onClick = { request.choice.complete(null) }) { Text(stringResource(R.string.ui_cancel), color = Color.White) }
            }
        }
    }
}

/** The core's own words stay English whatever Settings' language is (#39), also those it shares with Settings (the
 *  devices' names, "active today"): its content with English resources. */
@Composable private fun English(content: @Composable () -> Unit) {
    val context = LocalContext.current
    val configuration = androidx.compose.ui.platform.LocalConfiguration.current
    val english = remember(context, configuration) {
        context.createConfigurationContext(android.content.res.Configuration(configuration).apply { setLocale(java.util.Locale.ENGLISH) })
    }
    CompositionLocalProvider(LocalContext provides english, androidx.compose.ui.platform.LocalResources provides english.resources, content = content)
}
