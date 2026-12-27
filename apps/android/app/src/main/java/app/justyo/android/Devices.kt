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
 *  door, and one taken out since ([ownDoor] false) opens nothing. */
internal fun ownCopyOpens(backedUp: Boolean, ownDoor: Boolean, enforced: Boolean): Boolean = backedUp && (ownDoor || !enforced)

/** Reads the vault for Settings: the [doors] as the hub has them now, or the copy here where it is not reached, and
 *  only then the [ways] back (null: not asked for). Read before, they would warn of what another device has set right. */
internal suspend fun readVault(doors: suspend () -> List<YoVaultDoor>, show: (List<YoVaultDoor>) -> Unit,
    ways: (suspend () -> WaysBack?)?): WaysBack? {
    show(try { doors() } catch (e: CancellationException) { throw e } catch (_: Exception) { emptyList() })
    return try { ways?.invoke() } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
}

/** What Security tells of the ways back into the account (Oy spec 2.6) beside its own switches: another device's cloud
 *  copy and the nudge. [devices]: the account's; null: not known (offline), and none is said to be the only one. */
internal class WaysBack(doors: List<YoVaultDoor>, status: YoBackupStatus, passkeys: Boolean = passkeysOffered(),
    ownDoor: ByteArray? = null, devices: Int? = null) {
    private fun door(doors: List<YoVaultDoor>, kind: Int) = doors.firstOrNull { it.kind.toInt() == kind }
    /** Another device's cloud copy: the vault does not say whose (an iPhone's iCloud Keychain, another Android's Google
     *  backup), nor whether it ever got there, only whether it was used. This phone's own door ([ownDoor],
     *  its id) is not among them, whether or not it is backed up. */
    val cloudBackup = doors.filter { it.kind.toInt() == 3 && !it.id.contentEquals(ownDoor) }.takeIf { it.isNotEmpty() }
        ?.let { clouds -> if (clouds.any { it.confirmed }) R.string.ways_used else R.string.ways_not_confirmed }
    val nudge = when (status) {
        // A phone that can make no passkey (F-Droid below Android 14) is told of the recovery key alone.
        YoBackupStatus.KEYCHAIN_ONLY -> if (passkeys) R.string.ways_second else R.string.ways_second_key
        YoBackupStatus.ONLY_THIS_DEVICE -> when {
            devices == 1 -> if (passkeys) R.string.ways_only_this else R.string.ways_only_this_key
            else -> if (passkeys) R.string.ways_only_linked else R.string.ways_only_linked_key
        }
        else -> null
    }
}

/** The [devices] another one of the account's is [called] the same as ("Computer" and "Computer"): these are shown with
 *  their number, which the hub gives each once, and when they were linked. */
internal fun sameNamed(devices: List<YoDevice>, called: (YoDevice) -> String): Set<UByte> =
    devices.groupBy { called(it).trim().lowercase() }.values.filter { it.size > 1 }.flatten().mapTo(mutableSetOf()) { it.number }

@Composable private fun YoDevice.called() = name?.takeIf { it.isNotEmpty() } ?: stringResource(platform())

@Composable private fun sameNamed(devices: List<YoDevice>): Set<UByte> {
    val platforms = devices.associate { it.number to it.called() }
    return sameNamed(devices) { platforms.getValue(it.number) }
}

@Composable private fun YoDevice.title(same: Set<UByte>) = if (number in same) "${called()} ($number)" else called()

/** When it was last active, and for one named as another when it was linked (to the hour at the hub, told by the day). */
@Composable private fun YoDevice.seen(same: Set<UByte>, own: Boolean = false): String {
    val seen = if (own) stringResource(R.string.md_this_device) else lastSeen(this)
    if (number !in same || createdAtMs == 0uL) return seen
    val linked = DateUtils.formatDateTime(LocalContext.current, createdAtMs.toLong(), DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH)
    return "$seen · ${stringResource(R.string.md_linked_on, linked)}"
}

@Composable internal fun DevicesPage(repo: Repository, hasVault: Boolean, ownNumber: UByte?, devices: List<YoDevice>?, loadError: String?, refresh: () -> Unit, scan: () -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var removeError by remember { mutableStateOf<String?>(null) }
    var removing by remember { mutableStateOf<YoDevice?>(null) }
    var naming by remember { mutableStateOf<String?>(null) }
    Section(null, null, Setting(stringResource(R.string.md_add_device), Icons.Default.QrCodeScanner, onClick = scan))
    if (loadError != null) {
        Text(loadError)
        TextButton(onClick = refresh) { Text(stringResource(R.string.settings_retry)) }
    }
    if (devices == null) {
        if (loadError == null) CircularProgressIndicator()
        return
    }
    val same = sameNamed(devices)
    Section(stringResource(R.string.md_devices_count, devices.size), null,
        *devices.map { device ->
            val own = ownNumber == device.number
            Setting(device.title(same), leading = { DeviceIcon(device) },
                supporting = device.seen(same, own),
                trailing = if (ownNumber == null) null else if (own) {
                    // The vault keeps the name.
                    if (!hasVault) null else { {
                        TextButton(onClick = { naming = device.name.orEmpty() }) { Text(stringResource(R.string.ways_rename)) }
                    } }
                } else { {
                    TextButton(onClick = { removeError = null; removing = device }) { Text(stringResource(R.string.settings_remove), color = MaterialTheme.colorScheme.error) }
                } })
        }.toTypedArray())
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
            title = { Text(stringResource(R.string.md_remove_title, device.title(same))) },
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

/** The devices one of which goes, one picked. */
@Composable private fun DeviceChoices(devices: List<YoDevice>, picked: UByte?, modifier: Modifier, enabled: Boolean = true, pick: (UByte) -> Unit) {
    val same = sameNamed(devices)
    Column(modifier.verticalScroll(rememberScrollState()).selectableGroup()) {
        devices.forEach { device ->
            val selected = picked == device.number
            ListItem(selected = selected, onClick = { pick(device.number) }, enabled = enabled,
                supportingContent = { Text(device.seen(same)) }, leadingContent = { DeviceIcon(device) },
                trailingContent = { RadioButton(selected, onClick = null) }) { Text(device.title(same)) }
        }
    }
}

/** One confirming tap before this account goes to the device that showed the code. With the account full, the device
 *  that goes for it is chosen here first: the new one could only fail, its code used up. */
@Composable internal fun LinkConfirmSheet(repo: Repository, offer: YoLinkOffer, onLinked: () -> Unit, onCancel: () -> Unit) {
    val context = LocalContext.current
    val res = LocalResources.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var dead by remember { mutableStateOf(false) }
    var counted by remember { mutableStateOf(false) }
    // The account is full: those one of which goes; null: there is room, or not known yet.
    var full by remember { mutableStateOf<List<YoDevice>?>(null) }
    var picked by remember { mutableStateOf<UByte?>(null) }
    suspend fun ask() = withContext(Dispatchers.IO) { devicesToChoose(repo.ownDevices(), repo.deviceNumber()) }
    suspend fun remove(number: UByte) = withContext(Dispatchers.IO) {
        try { repo.removeDevice(number) }
        catch (e: YoException.Refused) {
            // Gone already (its removal's answer lost, or removed elsewhere), and only then as good as removed.
            if (e.status.toInt() != 404 || repo.ownDevices().any { it.number == number }) throw e
        }
    }
    LaunchedEffect(Unit) {
        // Not known (no connection): asked again by Link.
        val found = try { ask() } catch (e: CancellationException) { throw e } catch (_: Exception) { return@LaunchedEffect }
        if (!busy && !counted) { full = found; counted = true }
    }
    FittedSheet(onDismissRequest = { if (!busy) onCancel() }) {
        Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Icon(Icons.Default.Smartphone, null)
            Text(stringResource(if (dead) R.string.md_code_expired else R.string.md_confirm_title), style = MaterialTheme.typography.headlineSmall)
            if (!dead) Text(stringResource(R.string.md_confirm_message))
            full?.takeIf { !dead }?.let { devices ->
                Text(stringResource(R.string.md_limit_choose), style = MaterialTheme.typography.titleSmall)
                DeviceChoices(devices, picked, Modifier.weight(1f, fill = false), enabled = !busy) { picked = it }
            }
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
                                if (!counted) { full = ask(); counted = true }
                                if (full != null && picked == null) return@launch // one is to be picked first
                                val linked = linkedMakingRoom(picked,
                                    check = { withContext(Dispatchers.IO) { repo.checkLink(offer) } },
                                    remove = { remove(it) },
                                    freed = { full = null; picked = null },
                                    approve = { withContext(Dispatchers.IO) { repo.approveDevice(offer) } })
                                if (linked) onLinked()
                                else { error = res.getString(R.string.md_expired_other); dead = true }
                            } catch (e: CancellationException) { throw e }
                            catch (e: Exception) {
                                repo.ifReplaced(e, origin)
                                error = friendlyError(context, e)
                            } finally { busy = false }
                        }
                    }, enabled = !busy && (full == null || picked != null)) {
                        Text(stringResource(if (full == null) R.string.settings_link else R.string.md_remove_link))
                    }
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
            friend = inviteOf(url.toUri())?.takeIf { usernameValid(invitedName(it)) }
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
    friend?.let { invited ->
        val name = invitedName(invited)
        AlertDialog(onDismissRequest = { friend = null },
            title = { Text(stringResource(R.string.md_add_title, name.uppercase())) },
            text = { Text(stringResource(R.string.md_add_message, name)) },
            confirmButton = { TextButton(onClick = {
                friend = null
                onFriendAdded()
                repo.command { add(name, mark = invitedMark(invited)) }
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
                DeviceChoices(request.devices, picked, Modifier.weight(1f)) { picked = it }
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
