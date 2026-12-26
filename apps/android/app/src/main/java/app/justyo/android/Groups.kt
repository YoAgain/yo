@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class, androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)
package app.justyo.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.graphics.Color
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ExitToApp
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.yo.LeftOut
import uniffi.yo.NotAdded
import uniffi.yo.ReportReason
import uniffi.yo.YoException

/** A new group (iOS NewGroup): a name, then friends, as many as the hub's groups take. Standard sheet, fields and list items. */
@Composable
fun GroupSheet(model: YoViewModel, state: AppState, onClose: () -> Unit) = YoSystemTheme {
    var name by remember { mutableStateOf("") }
    var search by remember { mutableStateOf("") }
    var members by remember { mutableStateOf(setOf<String>()) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var size by remember { mutableIntStateOf(GROUP_SIZE) }
    LaunchedEffect(Unit) {
        size = withContext(Dispatchers.IO) { model.repository.knownGroupSize() }
        size = withContext(Dispatchers.IO) { model.repository.groupSize() }
    }
    // Chosen past the limit the hub named meanwhile.
    val over = groupOver(members.size, size)
    var waits by remember { mutableStateOf(false) }
    LaunchedEffect(members) { waits = withContext(Dispatchers.IO) { model.repository.groupWaits(members.toList()) } }
    val canCreate = name.isNotBlank() && members.isNotEmpty() && over == 0 && !busy
    val friends by produceState(emptyList<Person>(), state.friends, search) {
        value = withContext(Dispatchers.Default) { groupChoices(state.friends, search) }
    }
    val focus = LocalFocusManager.current
    val create = {
        if (canCreate) {
            focus.clearFocus()
            val groupName = name.trim()
            val selected = members.toList()
            busy = true
            failed = false
            model.repository.command {
                val success = try { createGroup(groupName, selected); true }
                catch (e: CancellationException) { throw e }
                catch (e: Exception) { if (e is YoException.Replaced) throw e; Problems.report(e); false }
                withContext(Dispatchers.Main.immediate) { busy = false; failed = !success; if (success) onClose() }
            }
        }
    }
    // As iOS NewGroup: Cancel, the title, Create in the bar; the name, the search, then the members with a tick.
    FittedSheet(onDismissRequest = { if (!busy) onClose() }, dragHandle = null) {
        CenterAlignedTopAppBar(
            title = { Text(stringResource(R.string.ui_add_group), maxLines = 1) },
            navigationIcon = { IconButton(onClick = onClose, enabled = !busy) { Icon(Icons.Default.Close, stringResource(R.string.ui_cancel)) } },
            actions = { TextButton(onClick = create, enabled = canCreate) { Text(stringResource(R.string.ui_create)) } },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Transparent),
            windowInsets = WindowInsets(0),
        )
        val field = TextFieldDefaults.colors(
            focusedContainerColor = MaterialTheme.colorScheme.surfaceBright, unfocusedContainerColor = MaterialTheme.colorScheme.surfaceBright,
            disabledContainerColor = MaterialTheme.colorScheme.surfaceBright,
            focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent, disabledIndicatorColor = Color.Transparent,
        )
        val many = members.size + 1
        PeopleList {
            item(key = "name") {
                TextField(name, { name = utf8Limit(it, 32) }, Modifier.fillMaxWidth(), enabled = !busy, singleLine = true,
                    placeholder = { Text(stringResource(R.string.ui_group_name)) }, shape = MaterialTheme.shapes.large, colors = field,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { focus.clearFocus() }))
            }
            item(key = "search") { FriendSearch(search, { search = it }, Modifier.padding(top = 12.dp, bottom = 20.dp), enabled = !busy) }
            if (failed) item(key = "failed") { GroupNote(stringResource(R.string.group_create_failure), error = true) }
            item(key = "members") {
                PeopleTitle(if (nearGroupSize(many, size)) stringResource(R.string.group_member_limit, many, size)
                    else stringResource(R.string.ui_members) + " · " + many)
            }
            if (over > 0) item(key = "over") { GroupNote(stringResource(R.string.group_too_many, over)) }
            if (waits) item(key = "waits") { GroupNote(stringResource(R.string.group_waits)) }
            people(friends, me = state.username.orEmpty()) { friend ->
                val selected = friend.user in members
                Setting(friend.name, leading = { SettingsAvatar(friend.name, 40) }, checked = selected, checkbox = true,
                    enabled = !busy && (selected || members.size < size - 1),
                    onChecked = { on -> focus.clearFocus(); members = if (on) members + friend.user else members - friend.user })
            }
        }
    }
}

/** A sheet's list of people: only the rows on the screen are made, however many friends there are. */
@Composable private fun ColumnScope.PeopleList(state: androidx.compose.foundation.lazy.LazyListState = rememberLazyListState(), content: LazyListScope.() -> Unit) =
    LazyColumn(Modifier.fillMaxWidth().weight(1f, fill = false), state, PaddingValues(start = 16.dp, end = 16.dp, bottom = 8.dp),
        verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap), content = content)

/** Rows of one section; [me]: this account first, ticked. */
private fun LazyListScope.people(rows: List<Person>, me: String? = null, row: (Person) -> Setting) {
    val first = if (me == null) 0 else 1
    val count = rows.size + first
    if (me != null) item(key = "me", contentType = "person") {
        SettingRow(Setting(me, leading = { SettingsAvatar(me, 40) }, checked = true, checkbox = true, enabled = false), ListItemDefaults.segmentedShapes(0, count))
    }
    itemsIndexed(rows, key = { _, person -> "user:" + person.user }, contentType = { _, _ -> "person" }) { index, person ->
        SettingRow(row(person), ListItemDefaults.segmentedShapes(index + first, count))
    }
}

@Composable private fun PeopleTitle(text: String, top: androidx.compose.ui.unit.Dp = 0.dp) =
    Text(text, Modifier.padding(start = 16.dp, top = top, bottom = 6.dp), style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant)

/** One short line in a group's sheet, said by TalkBack as it comes. */
@Composable private fun GroupNote(text: String, error: Boolean = false) =
    Text(text, Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp).semantics { liveRegion = LiveRegionMode.Polite },
        style = MaterialTheme.typography.bodyMedium, color = if (error) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)

@Composable private fun FriendSearch(search: String, onSearch: (String) -> Unit, modifier: Modifier, enabled: Boolean = true) {
    val focus = LocalFocusManager.current
    TextField(search, onSearch, modifier.fillMaxWidth(), enabled = enabled, singleLine = true,
        placeholder = { Text(stringResource(R.string.find_group_friends)) }, leadingIcon = { Icon(Icons.Default.Search, null) },
        shape = CircleShape, colors = TextFieldDefaults.colors(
            focusedContainerColor = MaterialTheme.colorScheme.surfaceBright, unfocusedContainerColor = MaterialTheme.colorScheme.surfaceBright,
            disabledContainerColor = MaterialTheme.colorScheme.surfaceBright,
            focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent, disabledIndicatorColor = Color.Transparent),
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search), keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }))
}

private enum class FriendAction { BLOCK, RENAME, LEAVE }

/**
 * A long press on a bar, as iOS's menu: what waits to be sent and the last Yo (greyed), then a friend's Block, Report
 * (Spam, Abuse, Something Else) and Remove; a group's Members, Rename and Leave (Delete Group with nobody else in it). A report asks to block too.
 * [leaving]: a group's swipe, straight to the menu's own Leave question without the sheet. [onRemove]: the list asks
 * ([RemoveFriendDialog]).
 */
@Composable fun FriendMenu(model: YoViewModel, friend: Friend, leaving: Boolean = false, onRemove: () -> Unit = {}, onClose: () -> Unit) = YoSystemTheme {
    val s by model.repository.state.collectAsStateWithLifecycle()
    val repo = model.repository
    val res = LocalResources.current
    var action by remember { mutableStateOf(if (leaving) FriendAction.LEAVE else null) }
    var rename by remember { mutableStateOf(friend.name) }
    var busy by remember { mutableStateOf(false) }
    var members by remember { mutableStateOf(false) }
    var reported by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<Pair<String, String>?>(null) }
    val stacks by repo.media.undo.collectAsStateWithLifecycle()
    if (members) { GroupMembersSheet(model, friend, onClose = { members = false; onClose() }); return@YoSystemTheme }
    if (!leaving) FittedSheet(onDismissRequest = onClose) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp)) {
            Text(friend.title, Modifier.padding(start = 8.dp, bottom = 16.dp),
                style = MaterialTheme.typography.headlineSmall)
            val activity = remember(s.lastSent[friend.key], s.lastReceived[friend.key]) {
                uniffi.yo.productLastActivity(s.lastSent[friend.key], s.lastReceived[friend.key], System.currentTimeMillis(), Words)
            }
            val waiting = stacks[friend.target]?.takeIf { it.kind != uniffi.yo.ListKind.YO }?.count?.toInt() ?: 0
            Section(null, null,
                if (waiting > 0) Setting(res.getQuantityString(R.plurals.photos_waiting, waiting, waiting), Icons.Default.PhotoLibrary, enabled = false) else null,
                Setting(activity.text, when (activity.direction) {
                    uniffi.yo.ProductDirection.SENT -> Icons.Default.ArrowUpward
                    uniffi.yo.ProductDirection.RECEIVED -> Icons.Default.ArrowDownward
                    uniffi.yo.ProductDirection.NEVER -> Icons.Default.Schedule
                }, enabled = false),
            )
            if (friend.group == null) {
                Section(null, null, Setting(stringResource(R.string.ui_block), Icons.Default.Block, onClick = { action = FriendAction.BLOCK }))
                Section(stringResource(R.string.report), null,
                    *ReportReason.entries.map { reason ->
                        Setting(stringResource(when (reason) { ReportReason.SPAM -> R.string.report_spam; ReportReason.ABUSE -> R.string.report_abuse; ReportReason.OTHER -> R.string.report_other }),
                            Icons.Default.Flag, enabled = !busy, onClick = {
                                busy = true
                                repo.command {
                                    try { report(friend, reason); reported = true; action = FriendAction.BLOCK }
                                    catch (e: CancellationException) { throw e }
                                    catch (e: Exception) {
                                        if (e is YoException.Replaced) throw e
                                        Problems.report(e)
                                        problem = res.getString(R.string.unable_to_report) to friendlyError(model.getApplication(), e)
                                    } finally { busy = false }
                                }
                            })
                    }.toTypedArray(),
                )
                Section(null, null,
                    Setting(stringResource(R.string.ui_remove), Icons.Default.Delete, danger = true, onClick = { onClose(); onRemove() }))
            } else {
                Section(null, null,
                    Setting(stringResource(R.string.ui_members), Icons.Default.Groups, onClick = { members = true }),
                    Setting(stringResource(R.string.ui_rename), Icons.Default.Edit, onClick = { rename = friend.name; action = FriendAction.RENAME }),
                    Setting(if (friend.alone) stringResource(R.string.delete_group) else res.getString(R.string.leave_group, friend.name),
                        if (friend.alone) Icons.Default.Delete else Icons.AutoMirrored.Filled.ExitToApp, danger = true, onClick = { action = FriendAction.LEAVE }),
                )
            }
            Spacer(Modifier.height(16.dp))
        }
    }
    problem?.let { (title, message) ->
        AlertDialog(onDismissRequest = { problem = null }, title = { Text(title) }, text = { Text(message) },
            confirmButton = { TextButton(onClick = { problem = null }) { Text(stringResource(android.R.string.ok)) } })
    }
    action?.let { pending ->
        val title = when (pending) {
            FriendAction.BLOCK -> if (reported) stringResource(R.string.thanks_for_reporting) else res.getString(R.string.block_name, friend.name)
            FriendAction.RENAME -> res.getString(R.string.rename_name, friend.name)
            FriendAction.LEAVE -> res.getString(if (friend.alone) R.string.delete_name else R.string.leave_name, friend.name)
        }
        val confirm = when (pending) {
            FriendAction.BLOCK -> res.getString(R.string.block_action_name, friend.name)
            FriendAction.RENAME -> stringResource(R.string.ui_rename)
            FriendAction.LEAVE -> stringResource(if (friend.alone) R.string.delete_action else R.string.leave_action)
        }
        val dismissAll = { action = null; if (reported || leaving) onClose() }
        AlertDialog(
            onDismissRequest = { if (!busy) dismissAll() },
            title = { Text(title) },
            text = {
                if (pending == FriendAction.RENAME) OutlinedTextField(rename, { rename = utf8Limit(it, 32) }, singleLine = true,
                    label = { Text(stringResource(R.string.ui_group_name)) })
                else Text(when (pending) {
                    FriendAction.LEAVE -> stringResource(
                        if (friend.alone) R.string.group_alone_delete else R.string.ui_you_won_t_get_its_yos_any_more_a_member_can_add_you_again)
                    else -> if (reported) res.getString(R.string.block_too, friend.name) else stringResource(R.string.ui_you_won_t_get_their_yos_unblock_them_in_your_profile)
                })
            },
            confirmButton = {
                TextButton(enabled = !busy && (pending != FriendAction.RENAME || rename.isNotBlank()), onClick = {
                    busy = true
                    repo.command {
                        try {
                            when (pending) {
                                FriendAction.BLOCK -> block(friend, true)
                                FriendAction.RENAME -> groupChange(friend, rename = rename)
                                FriendAction.LEAVE -> leaveGroup(friend)
                            }
                            action = null; onClose()
                        } finally { busy = false }
                    }
                }) { Text(confirm) }
            },
            dismissButton = { TextButton(onClick = dismissAll, enabled = !busy) {
                Text(stringResource(if (reported && pending == FriendAction.BLOCK) R.string.not_now else R.string.ui_cancel)) } },
        )
    }
}

/** "Remove NAME?", before a friend goes off the list: from the swipe, the menu and TalkBack's action alike. */
@Composable internal fun RemoveFriendDialog(friend: Friend, onCancel: () -> Unit, onRemove: () -> Unit) = YoSystemTheme {
    AlertDialog(onDismissRequest = onCancel,
        title = { Text(stringResource(R.string.md_remove_title, friend.title)) },
        confirmButton = { TextButton(onClick = onRemove) {
            Text(stringResource(R.string.settings_remove), color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = onCancel) { Text(stringResource(R.string.settings_cancel)) } })
}

/** A group's members, as iOS's sheet: this account ticked, each member removable (asked first); friends not in it to
 *  tick, as many as the hub's limit leaves room for, added together with Add. Who could not be is named with the reason. */
@Composable private fun GroupMembersSheet(model: YoViewModel, group: Friend, onClose: () -> Unit) {
    val s by model.repository.state.collectAsStateWithLifecycle()
    val repo = model.repository
    val res = LocalResources.current
    var members by remember { mutableStateOf<List<String>?>(null) }
    var chosen by remember { mutableStateOf(setOf<String>()) }
    var leftOut by remember { mutableStateOf(emptyList<LeftOut>()) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var search by remember { mutableStateOf("") }
    var removing by remember { mutableStateOf<Person?>(null) }
    var size by remember { mutableIntStateOf(GROUP_SIZE) }
    LaunchedEffect(Unit) {
        size = withContext(Dispatchers.IO) { repo.knownGroupSize() }
        size = withContext(Dispatchers.IO) { repo.groupSize() }
    }
    LaunchedEffect(group.group) { members = withContext(Dispatchers.IO) { repo.groupMembers(group) } }
    var waits by remember { mutableStateOf(false) }
    LaunchedEffect(chosen) { waits = withContext(Dispatchers.IO) { repo.groupWaits(chosen.toList()) } }
    val me = remember { repo.widgetAccount() }
    val unknown = stringResource(R.string.group_unknown_member)
    val rows by produceState<GroupRows?>(null, s.friends, members, search) {
        val current = members ?: return@produceState
        value = withContext(Dispatchers.Default) { groupRows(s.friends, current, me, search, unknown) }
    }
    val list = rememberLazyListState()
    /** What the change left out, or that it failed, is said on top: the list goes there. */
    fun change(work: suspend Repository.() -> List<LeftOut>) {
        busy = true; failed = false; leftOut = emptyList()
        repo.command {
            try {
                val out = work()
                val now = groupMembers(group)
                withContext(Dispatchers.Main.immediate) { members = now; chosen = emptySet(); leftOut = out }
            }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) { if (e is YoException.Replaced) throw e; Problems.report(e); failed = true }
            finally { busy = false }
        }
    }
    LaunchedEffect(failed, leftOut) { if (failed || leftOut.isNotEmpty()) list.animateScrollToItem(0) }
    val count = members.orEmpty().size
    val focus = LocalFocusManager.current
    FittedSheet(onDismissRequest = onClose, dragHandle = null) {
        CenterAlignedTopAppBar(
            title = { Text(group.name, maxLines = 1) },
            actions = {
                if (chosen.isEmpty()) TextButton(onClick = onClose) { Text(stringResource(R.string.ui_done)) }
                else TextButton(enabled = !busy, onClick = {
                    focus.clearFocus()
                    val users = chosen.toList()
                    change { groupAdd(group, users) }
                }) { Text(stringResource(R.string.group_add_count, chosen.size)) }
            },
            colors = TopAppBarDefaults.topAppBarColors(containerColor = Color.Transparent),
            windowInsets = WindowInsets(0),
        )
        PeopleList(list) {
            item(key = "search") { FriendSearch(search, { search = it }, Modifier.padding(bottom = 20.dp)) }
            val shown = rows
            if (shown == null) {
                item(key = "loading") { Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) { LoadingIndicator() } }
                return@PeopleList
            }
            if (failed) item(key = "failed") { GroupNote(stringResource(R.string.group_change_failed)) }
            leftOutNames(leftOut) { user -> s.friends.firstOrNull { it.user == user && it.group == null }?.name ?: unknown }.forEach { (why, names) ->
                item(key = why) {
                    GroupNote(stringResource(when (why) {
                        NotAdded.FULL -> R.string.group_left_full
                        NotAdded.BLOCKED -> R.string.group_left_blocked
                        NotAdded.OUTDATED -> R.string.group_left_outdated
                        NotAdded.FAILED -> R.string.group_left_failed
                    }, names))
                }
            }
            item(key = "members") { PeopleTitle(stringResource(R.string.ui_members) + " · " + count) }
            people(shown.members, me = s.username.orEmpty()) { person ->
                Setting(person.name, leading = { SettingsAvatar(person.name, 40) }, checked = true, checkbox = true, enabled = !busy,
                    onChecked = { removing = person })
            }
            if (shown.others.isNotEmpty()) {
                val many = count + chosen.size
                item(key = "add") {
                    PeopleTitle(stringResource(R.string.ui_add_friends) +
                        if (nearGroupSize(many, size)) " · " + res.getString(R.string.member_count, many, maxOf(size, count)) else "", top = 20.dp)
                }
                if (waits) item(key = "waits") { GroupNote(stringResource(R.string.group_waits)) }
                people(shown.others) { person ->
                    val selected = person.user in chosen
                    Setting(person.name, leading = { SettingsAvatar(person.name, 40) }, checked = selected, checkbox = true,
                        enabled = !busy && (selected || many < size),
                        onChecked = { on -> chosen = if (on) chosen + person.user else chosen - person.user })
                }
            }
        }
    }
    removing?.let { (user, name) ->
        AlertDialog(onDismissRequest = { removing = null }, title = { Text(res.getString(R.string.remove_name, name)) },
            text = { Text(stringResource(R.string.ui_they_won_t_get_the_group_s_yos_any_more)) },
            confirmButton = { TextButton(onClick = { removing = null; change { groupChange(group, remove = listOf(user)); emptyList() } }) { Text(res.getString(R.string.remove_action_name, name)) } },
            dismissButton = { TextButton(onClick = { removing = null }) { Text(stringResource(R.string.ui_cancel)) } })
    }
}
