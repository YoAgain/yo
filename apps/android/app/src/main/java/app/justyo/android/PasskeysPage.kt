@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)
package app.justyo.android

import android.app.Activity
import android.app.KeyguardManager
import android.text.format.DateUtils
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Fingerprint
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.credentials.exceptions.CreateCredentialCancellationException
import androidx.credentials.exceptions.CreateCredentialException
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.GetCredentialException
import androidx.compose.runtime.saveable.rememberSaveable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.yo.*

private fun YoVaultDoor.displayName(fallback: String) = name?.takeIf { it.isNotEmpty() } ?: fallback

/** Passkeys the page lets an account add: a short list one can tell apart (the core takes up to `maxPasskeys()`). */
internal const val PASSKEY_LIMIT = 5

@Composable internal fun PasskeysPage(repo: Repository, doors: List<YoVaultDoor>, toConfirm: Boolean, refresh: () -> Unit,
    onNewRecoveryKey: () -> Unit) {
    val context = LocalContext.current
    val res = LocalResources.current
    val scope = rememberCoroutineScope()
    val passkeys = remember(doors) { doors.filter { it.kind.toInt() == 2 } }
    val recoveryConfirmed = remember(doors) { doors.firstOrNull { it.kind.toInt() == 1 }?.confirmed == true }
    val limit = remember { minOf(PASSKEY_LIMIT, maxPasskeys().toInt()) }
    val atLimit = passkeys.size >= limit

    var busy by remember { mutableStateOf(false) }
    var adding by remember { mutableStateOf(false) }
    var askingWhich by remember { mutableStateOf(false) }
    // The passkey the account has already, instead of a new one. Saved: the screen lock may outlive this activity, and
    // forgotten, a new one would be made in its place.
    var confirming by rememberSaveable { mutableStateOf(false) }
    var menuFor by remember { mutableStateOf<String?>(null) }
    var renaming by remember { mutableStateOf<YoVaultDoor?>(null) }
    var newName by remember { mutableStateOf("") }
    var removing by remember { mutableStateOf<YoVaultDoor?>(null) }
    var needsLock by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }

    fun runAdd() {
        if (busy || atLimit) return
        busy = true
        adding = true
        scope.launch {
            val origin = repo.sessions.origin
            try {
                val account = withContext(Dispatchers.IO) { repo.passkeyAccount() } ?: return@launch
                val fresh = withContext(Dispatchers.IO) { repo.syncedVaultDoors().filter { it.kind.toInt() == 2 } }
                // Another device may have added some meanwhile.
                if (fresh.size >= limit) { refresh(); return@launch }
                val exclude = fresh.mapNotNull { it.credential?.takeIf { c -> c.isNotEmpty() } }
                val id = if (confirming) withContext(Dispatchers.IO) { repo.pendingPasskey() } else try {
                    Passkeys.create(context, account.first, account.second, exclude).also { made ->
                        withContext(Dispatchers.IO) { repo.notePasskey(made, origin) }
                    }
                } catch (_: CreateCredentialCancellationException) {
                    return@launch
                } catch (e: CreateCredentialException) {
                    if (Passkeys.isExcluded(e)) {
                        problem = res.getString(R.string.passkey_already_exists)
                    } else {
                        android.util.Log.w("YoPasskey", "passkey create failed: ${e::class.simpleName}")
                        problem = res.getString(R.string.passkey_create_failed)
                    }
                    return@launch
                }
                val answer = try {
                    // None made here: one of before the vault, whichever the person picks of this account.
                    if (id != null) Passkeys.confirm(context, id, account.second)
                    else Passkeys.assert(context).also { check(it.user.contentEquals(account.second)) { res.getString(R.string.passkey_try_again) } }
                } catch (_: GetCredentialCancellationException) {
                    return@launch
                } catch (e: IllegalArgumentException) {
                    withContext(Dispatchers.IO) { repo.notePasskey(null, origin) }
                    problem = e.message?.takeIf { it.isNotBlank() } ?: res.getString(R.string.settings_passkey_prf_required)
                    return@launch
                } catch (e: GetCredentialException) {
                    android.util.Log.w("YoPasskey", "passkey confirm failed: ${e::class.simpleName}")
                    problem = res.getString(R.string.passkey_try_again)
                    return@launch
                }
                withContext(Dispatchers.IO) {
                    if (id == null && fresh.any { it.credential?.contentEquals(answer.credential) == true }) {
                        repo.settlePasskey(origin); return@withContext // a door already
                    }
                    val next = repo.vaultDoors().count { it.kind.toInt() == 2 } + 1
                    repo.addPasskeyDoor(answer.prf, answer.credential, res.getString(R.string.passkey_default_numbered, next), account.second)
                    if (id == null) repo.settlePasskey(origin)
                }
                refresh()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                repo.ifReplaced(e, origin)
                problem = friendlyError(context, e)
            } finally {
                busy = false
                adding = false
                confirming = false
                refresh()
            }
        }
    }

    val auth = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        if (result.resultCode == Activity.RESULT_OK) runAdd()
    }

    fun requestAdd(existing: Boolean = false) {
        if (busy || atLimit) return
        confirming = existing
        @Suppress("DEPRECATION")
        val intent = context.getSystemService(KeyguardManager::class.java).createConfirmDeviceCredentialIntent(
            res.getString(R.string.passkeys_title),
            res.getString(R.string.ui_confirm_it_s_you),
        )
        if (intent != null) auth.launch(intent) else needsLock = true
    }

    Text(
        stringResource(R.string.passkeys_header),
        Modifier.padding(horizontal = 16.dp, vertical = 6.dp).padding(bottom = 12.dp),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    // None added where this phone can make none (F-Droid below Android 14): the list still shows, to remove one.
    if (passkeysOffered()) Section(
        null,
        if (atLimit) pluralStringResource(R.plurals.passkeys_limit, limit, limit) else null,
        Setting(
            stringResource(R.string.passkey_add),
            Icons.Default.Add,
            enabled = !busy && !atLimit,
            trailing = if (adding) { { CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp) } } else null,
            onClick = {
                scope.launch {
                    // Not known: asked.
                    if (withContext(Dispatchers.IO) { runCatching { repo.asksForPasskey() }.getOrDefault(true) }) askingWhich = true
                    else requestAdd()
                }
            },
        ),
    )
    val fallbackName = stringResource(R.string.settings_passkey)
    if (toConfirm && passkeysOffered()) Section(
        null,
        stringResource(R.string.passkey_confirm_once),
        Setting(
            fallbackName,
            Icons.Default.Fingerprint,
            supporting = stringResource(R.string.ways_not_confirmed),
            trailing = {
                TextButton(enabled = !busy, onClick = { requestAdd(existing = true) }) { Text(stringResource(R.string.passkey_confirm)) }
            },
        ),
    )
    if (passkeys.isNotEmpty()) {
        Section(
            null,
            null,
            *passkeys.map { passkey ->
                val idHex = passkey.id.hex()
                val added = DateUtils.formatDateTime(
                    context,
                    passkey.createdMs.toLong(),
                    DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH,
                )
                Setting(
                    passkey.displayName(fallbackName),
                    Icons.Default.Fingerprint,
                    supporting = stringResource(R.string.passkey_added_on, added),
                    trailing = {
                        Box(contentAlignment = Alignment.Center) {
                            IconButton(onClick = { menuFor = idHex }, enabled = !busy) {
                                Icon(Icons.Default.MoreVert, stringResource(R.string.passkey_actions))
                            }
                            DropdownMenu(menuFor == idHex, onDismissRequest = { if (menuFor == idHex) menuFor = null }) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.ways_rename)) },
                                    onClick = {
                                        menuFor = null
                                        renaming = passkey
                                        newName = passkey.name.orEmpty()
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.settings_remove), color = MaterialTheme.colorScheme.error) },
                                    onClick = {
                                        menuFor = null
                                        removing = passkey
                                    },
                                )
                            }
                        }
                    },
                )
            }.toTypedArray(),
        )
    }

    if (askingWhich) AlertDialog(
        onDismissRequest = { askingWhich = false },
        title = { Text(stringResource(R.string.passkey_have_one)) },
        text = { Text(stringResource(R.string.passkey_may_replace)) },
        confirmButton = {
            Column(horizontalAlignment = Alignment.End) {
                TextButton(onClick = { askingWhich = false; requestAdd(existing = true) }) { Text(stringResource(R.string.passkey_confirm)) }
                TextButton(onClick = { askingWhich = false; requestAdd() }) { Text(stringResource(R.string.passkey_create_new)) }
            }
        },
        dismissButton = {
            TextButton(onClick = { askingWhich = false }) { Text(stringResource(R.string.settings_cancel)) }
        },
    )

    renaming?.let { passkey ->
        AlertDialog(
            onDismissRequest = { if (!busy) renaming = null },
            title = { Text(stringResource(R.string.passkey_rename_title)) },
            text = {
                Column {
                    OutlinedTextField(newName, { newName = it.take(32) }, singleLine = true)
                    Text(stringResource(R.string.ways_name_message))
                }
            },
            confirmButton = {
                TextButton(enabled = !busy, onClick = {
                    val trimmed = newName.take(32)
                    busy = true
                    scope.launch {
                        val origin = repo.sessions.origin
                        try {
                            withContext(Dispatchers.IO) { repo.renamePasskeyDoor(passkey.id, trimmed) }
                            renaming = null
                            refresh()
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            repo.ifReplaced(e, origin)
                            problem = friendlyError(context, e)
                            renaming = null
                        } finally {
                            busy = false
                        }
                    }
                }) { Text(stringResource(R.string.ways_save)) }
            },
            dismissButton = {
                TextButton(enabled = !busy, onClick = { renaming = null }) { Text(stringResource(R.string.settings_cancel)) }
            },
        )
    }

    removing?.let { passkey ->
        val messageRes = if (passkeys.size == 1 && !recoveryConfirmed) R.string.passkey_remove_last_message
            else R.string.passkey_remove_message
        // `newKey`: then a new recovery key (the vault re-keys without asking any passkey), shown to be saved.
        fun remove(newKey: Boolean) {
            busy = true
            scope.launch {
                val origin = repo.sessions.origin
                try {
                    withContext(Dispatchers.IO) { repo.removePasskeyDoor(passkey.id) }
                    removing = null
                    refresh()
                    if (newKey) {
                        try {
                            withContext(Dispatchers.IO) {
                                repo.turnOffRecovery { withContext(Dispatchers.Main) { Passkeys.assert(context) } }
                            }
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            // The passkey is out already: said so, and where the new key is made by hand.
                            problem = res.getString(R.string.passkey_removed_key_failed, friendlyError(context, e))
                            return@launch
                        }
                        onNewRecoveryKey()
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    repo.ifReplaced(e, origin)
                    problem = friendlyError(context, e)
                    removing = null
                } finally {
                    busy = false
                }
            }
        }
        AlertDialog(
            onDismissRequest = { if (!busy) removing = null },
            title = { Text(stringResource(R.string.md_remove_title, passkey.displayName(fallbackName))) },
            // Whoever opened the vault through a passkey may know what it holds, the recovery key too.
            text = { Text(stringResource(messageRes) + " " + stringResource(R.string.passkey_remove_suspicion)) },
            confirmButton = {
                Column(horizontalAlignment = Alignment.End) {
                    TextButton(enabled = !busy, onClick = { remove(newKey = false) }) {
                        Text(stringResource(R.string.settings_remove), color = MaterialTheme.colorScheme.error)
                    }
                    TextButton(enabled = !busy, onClick = { remove(newKey = true) }) {
                        Text(stringResource(R.string.passkey_remove_new_key), color = MaterialTheme.colorScheme.error)
                    }
                }
            },
            dismissButton = {
                TextButton(enabled = !busy, onClick = { removing = null }) { Text(stringResource(R.string.settings_cancel)) }
            },
        )
    }

    if (needsLock) {
        AlertDialog(
            onDismissRequest = { needsLock = false },
            title = { Text(stringResource(R.string.problem_needs_screen_lock)) },
            text = { Text(stringResource(R.string.passkey_needs_screen_lock)) },
            confirmButton = {
                TextButton(onClick = {
                    needsLock = false
                    openSystemSettings(context, android.provider.Settings.ACTION_SECURITY_SETTINGS)
                }) { Text(stringResource(R.string.settings_settings)) }
            },
            dismissButton = {
                TextButton(onClick = { needsLock = false }) { Text(stringResource(R.string.settings_cancel)) }
            },
        )
    }

    problem?.let { message ->
        AlertDialog(
            onDismissRequest = { problem = null },
            text = { Text(message) },
            confirmButton = {
                TextButton(onClick = { problem = null }) { Text(stringResource(android.R.string.ok)) }
            },
        )
    }
}
