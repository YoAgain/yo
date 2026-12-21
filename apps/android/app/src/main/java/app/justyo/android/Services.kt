package app.justyo.android

import android.text.format.DateUtils
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import uniffi.yo.*

/**
 * Settings › Devices › Services: the services this account is connected with (IFTTT…), since when, and Disconnect.
 * The core keeps the connections (synced, the same on every device); Disconnect is its disconnect: the service is told,
 * end-to-end encrypted, and forgets this account.
 */
internal data class ConnectedService(val user: String, val name: String, val phase: Phase, val sinceMs: Long?) {
    enum class Phase { CONNECTED, CONNECTING, DISCONNECTING }
}

/** Connected, on the way there, or on the way out; refused or ended ones are not shown. `sinceMs` 0: not said. */
internal fun connectedService(c: YoConnection, sinceMs: ULong): ConnectedService? {
    val phase = when {
        c.ending -> ConnectedService.Phase.DISCONNECTING
        c.connected -> ConnectedService.Phase.CONNECTED
        c.waiting -> ConnectedService.Phase.CONNECTING
        else -> return null
    }
    val since = sinceMs.toLong().takeIf { phase == ConnectedService.Phase.CONNECTED && it > 0 }
    return ConnectedService(c.user, c.name, phase, since)
}

@Composable internal fun ServicesSection(repo: Repository) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    // Again when a service answered (connected, ended), or another device of the account changed one.
    val changed by remember { repo.state.map { it.connectionsChanged }.distinctUntilChanged() }.collectAsState(0)
    var services by remember { mutableStateOf<List<ConnectedService>>(emptyList()) }
    var leaving by remember { mutableStateOf<ConnectedService?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    suspend fun load() { services = withContext(Dispatchers.IO) { runCatching { repo.connectedServices() }.getOrDefault(emptyList()) } }
    LaunchedEffect(changed) { load() }
    if (services.isEmpty()) {
        Section(stringResource(R.string.services_title), stringResource(R.string.services_footer_none),
            Setting(stringResource(R.string.services_none), enabled = false))
        return
    }
    Section(stringResource(R.string.services_title), stringResource(R.string.services_footer),
        *services.map { service ->
            Setting(service.name, leading = { SettingsAvatar(service.name, 32) },
                supporting = when (service.phase) {
                    ConnectedService.Phase.CONNECTING -> stringResource(R.string.services_connecting)
                    ConnectedService.Phase.DISCONNECTING -> stringResource(R.string.services_disconnecting)
                    ConnectedService.Phase.CONNECTED -> service.sinceMs?.let {
                        stringResource(R.string.services_connected_since,
                            DateUtils.formatDateTime(context, it, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH or DateUtils.FORMAT_SHOW_YEAR))
                    } ?: stringResource(R.string.services_connected)
                },
                trailing = if (service.phase != ConnectedService.Phase.CONNECTED) null else { {
                    TextButton(onClick = { error = null; leaving = service }) {
                        Text(stringResource(R.string.services_disconnect), color = MaterialTheme.colorScheme.error)
                    }
                } })
        }.toTypedArray())
    leaving?.let { service ->
        AlertDialog(onDismissRequest = { if (!busy) leaving = null },
            title = { Text(stringResource(R.string.services_disconnect_title, service.name)) },
            text = {
                androidx.compose.foundation.layout.Column {
                    Text(stringResource(R.string.services_disconnect_message, service.name))
                    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                }
            },
            confirmButton = { TextButton(enabled = !busy, onClick = {
                busy = true
                scope.launch {
                    val origin = repo.sessions.origin
                    try {
                        withContext(Dispatchers.IO) { repo.disconnectService(service.user) }
                        leaving = null
                        load()
                    } catch (e: CancellationException) { throw e }
                    catch (e: Exception) {
                        repo.ifReplaced(e, origin)
                        error = friendlyError(context, e)
                    } finally { busy = false }
                }
            }) { Text(stringResource(R.string.services_disconnect), color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(enabled = !busy, onClick = { leaving = null }) { Text(stringResource(R.string.settings_cancel)) } })
    }
}
