package app.justyo.android

import java.io.File
import android.content.Context
import androidx.core.content.edit
import android.media.AudioAttributes
import android.util.Base64
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import uniffi.oy.SyncedItem
import uniffi.oy.syncedItemVersion
import uniffi.oy.syncedItemDecode
import uniffi.oy.syncedItemEncode
import uniffi.oy.syncedItemDoor
import uniffi.oy.syncedItemUpgraded
import uniffi.oy.syncedItemWithDoor
import uniffi.oy.newRecoveryKey
import uniffi.oy.recoveryKeyParse
import uniffi.yo.*

/** One client in one application process; share intents use this same repository, never a second writer. */
class Repository(private val context: Context, ownerScope: CoroutineScope) {
    private val mutable = MutableStateFlow(AppState())
    val state = mutable.asStateFlow()
    private val scope = CoroutineScope(ownerScope.coroutineContext + CoroutineExceptionHandler { _, error ->
        if (error is Exception && error !is CancellationException) {
            mutable.update { it.copy(error = friendlyError(context,error)) }
        } else if (error !is CancellationException) throw error
    })
    private val vault = Vault(context)
    private val synced = SyncedAccount(context)
    @Volatile private var passkeyBackup = false
    private val file by lazy {
        CoreState(context, object : StateDiagnostics {
            override fun failure(kind: String) = crashes.countStateFailure(kind)
        })
    }
    /** A sign-out the hub did not confirm, asking again (`PushOff`). */
    private val pushOff by lazy {
        PushOff(context.noBackupFilesDir, vault, object : StateDiagnostics {
            override fun failure(kind: String) = crashes.countStateFailure(kind)
        })
    }
    private fun retryPushOff() { if (pushOff.pending) scope.launch(Dispatchers.IO) { runCatching { pushOff.retry(transport) } } }
    /** This install's own device registration, to clean up a previous never-fetched one on re-register. */
    private val ownDevice by lazy {
        OwnDeviceCleanup(
            read = { vault.read(OwnDeviceCleanup.KEY) },
            write = { vault.write(OwnDeviceCleanup.KEY, it) },
        )
    }
    private fun recordRegistration(c: YoClient) {
        // First of all: from here on the vault says that someone is signed in, and a new account's kept secret goes.
        file.toDisk()
        val pending = ownDevice.onRegistered(c.userId(), c.deviceKey())
        if (pending.isNotEmpty()) cleanupOwnDevice(c)
    }
    private fun cleanupOwnDevice(c: YoClient) {
        val userId = c.userId()
        if (!ownDevice.hasPending(userId)) return
        val current = c.deviceKey()
        scope.launch(Dispatchers.IO) {
            val errors = ownDevice.cleanup(userId, current) { key ->
                try {
                    c.removeDeviceByKey(key)
                    OwnDeviceRemovalResult.Done
                } catch (e: YoException.Refused) {
                    if (e.status.toInt() == 404 || e.status.toInt() == 400) OwnDeviceRemovalResult.Done
                    else OwnDeviceRemovalResult.Retry("refused ${e.status}")
                } catch (_: YoException.Replaced) {
                    OwnDeviceRemovalResult.Stop
                } catch (_: YoException.Closed) {
                    OwnDeviceRemovalResult.Stop
                } catch (e: Exception) {
                    OwnDeviceRemovalResult.Retry(e.message ?: e::class.simpleName.orEmpty())
                }
            }
            for ((_, reason) in errors) {
                android.util.Log.w("Yo", "own-device cleanup deferred: $reason")
            }
        }
    }
    /** A friend without a name yet. */
    private val yoUser = context.getString(R.string.yo_user)
    val transport = HubTransport(context.getString(R.string.hub_unreachable), reached = { ok, started -> connection.reached(ok, started) },
        clockOff = { connection.clockOff(it) }, anew = { media.renewed(); online.trySend(Unit); repeater.now(); command { media.connected(sure = false) } },
        kept = { state.value.keepConnection }) { mutable.update { it.copy(update = true) } }
    /** "Offline" (`Reachability`), else what an action ran into (`Problems`), a tap on it tries again. */
    private inner class Connection {
        /** Told to [stuck]: a long or killed-in episode is reported. */
        val hub: Reachability = Reachability(scope) { stuck.offline(it); show() }
        fun reached(ok: Boolean, started: Long) {
            // Any answer of the hub counts for Status' "Connected" (a long poll answers only after 25 s).
            if (ok) { val now = android.os.SystemClock.elapsedRealtime(); if (now - (state.value.lastSync ?: 0) > 5000) mutable.update { it.copy(lastSync = now) } }
            hub.reached(ok, started)
        }
        /** The hub's certificate refused for its dates: reached, but the phone's clock is off. "Check Your Phone's
         *  Date & Time" instead of "Offline", until a request goes through (a tap on it opens the date settings). */
        fun clockOff(started: Long) {
            Problems.report(ProductProblem.WRONG_CLOCK)
            hub.there(started)
        }
        fun show(): Unit = present { connectivity(it, hub.offline, Problems.text.value) }
    }
    private val connection by lazy { Connection() }
    /** "Offline" tapped, as iOS (`Reconnect.now`): new connections and the inbox asked at once, whatever it waited for. Its
     *  round takes the core's outbox along; nothing is sent a second time, and no "Not Sent" goes without its own tap. */
    fun reconnect() = transport.reconnect { client?.hurry(); online.trySend(Unit); if (client != null) repeater.now(); listen() }
    /** A stuck "Offline" reported with the trail of the way to the hub. */
    val stuck by lazy {
        StuckOffline(context, crashes, scope).also { stuck ->
            stuck.flags = { "local ${if (connection.hub.local) 1 else 0}, remote ${if (connection.hub.remote) 1 else 0}" }
            HubTrail.note = { stuck.trail.note(it) }
            HubTrail.started = { method, path, kind -> stuck.trail.started("${OfflineTrail.route(method, path)} [$kind]") }
            HubTrail.ended = { token, outcome -> stuck.trail.ended(token, outcome) }
        }
    }
    /** The way to the hub of a sign-up's [step], which nobody waits on for long. */
    internal fun signUpLine(step: String) = SignUpLine(transport, step, renew = transport::renew, gaveUp = { stuck.signUp(it) })
    val sessions = Sessions<YoClient>()
    private val client: YoClient? get() = sessions.now?.client
    /** 0: signed out. */
    val sessionId: Long get() = sessions.now?.id ?: 0
    /** The client of [session], while that is the one signed in. */
    internal fun clientOf(session: Long) = sessions.now?.takeIf { it.id == session }?.client
    private val changes = Mutex()
    internal val pendingShares=PendingShares(context,vault,changes) { sessionId }
    private data class HubFeatures(val link: Boolean, val vault: YoVaultMode, val groupSend: Boolean)
    private val featuresLock = Any()
    @Volatile private var features: HubFeatures? = null
    @Volatile private var featuresAskedAtMs: Long? = null
    @Volatile private var deviceCapability: Boolean? = null

    fun cachedAddsDevices(): Boolean =
        deviceCapability ?: context.getSharedPreferences("devices", Context.MODE_PRIVATE).getBoolean("linking", false)

    private fun featuresDue(): Boolean {
        val at = featuresAskedAtMs ?: return true
        return android.os.SystemClock.elapsedRealtime() - at >= FEATURES_REFRESH_MS
    }

    /**
     * Reads `/.well-known/yo-hub` once (shared by device linking, vault mode and `group_send`), refreshed at start and
     * once a day while Yo stays running. Null: no connection or hub error (caller keeps its last known value).
     */
    private fun hubFeatures(force: Boolean = false): HubFeatures? = synchronized(featuresLock) {
        if (!force && !featuresDue()) return features
        val answer = try {
            transport.publicGet("/.well-known/yo-hub", 8)
        } catch (_: Exception) {
            return null
        }
        val (status, text) = answer
        val parsed = when (status) {
            200 -> {
                val answered = AnsweredTransport(status, text)
                val link = runCatching { JSONObject(text).optBoolean("link", false) }.getOrNull() ?: return null
                val mode = runCatching { vaultMode(answered) }.getOrNull() ?: return null
                val sendOnce = runCatching { hubGroupSend(answered) }.getOrNull() ?: return null
                HubFeatures(link = link, vault = mode, groupSend = sendOnce)
            }
            404 -> HubFeatures(link = false, vault = YoVaultMode.NOT_SHOWN, groupSend = false)
            else -> return null
        }
        features = parsed
        featuresAskedAtMs = android.os.SystemClock.elapsedRealtime()
        deviceCapability = parsed.link
        context.getSharedPreferences("devices", Context.MODE_PRIVATE).edit { putBoolean("linking", parsed.link) }
        parsed
    }

    /**
     * Whether the hub adds devices (`YO_ADD_DEVICES`): `/.well-known/yo-hub` says `"link": true` (a hub from before the
     * flag answers 404: off). Asked once per run (and daily); no answer keeps the last one and asks again next time.
     */
    suspend fun addsDevices(): Boolean = withContext(Dispatchers.IO) {
        deviceCapability ?: hubFeatures()?.link
            ?: context.getSharedPreferences("devices", Context.MODE_PRIVATE).getBoolean("linking", false)
    }

    fun disableDeviceLinks() { deviceCapability = false }
    fun ownDevices() = checkNotNull(client).ownDevices()
    fun deviceNumber() = checkNotNull(client).deviceNumber()
    /** Settings › Devices › Remove. */
    fun remove(device: YoDevice, name: String) { client?.let { c -> scope.launch(Dispatchers.IO) { removed.remove(c.userId(), device, name) } } }
    private fun devicesChanged() = mutable.update { it.copy(devicesChanged = it.devicesChanged + 1) }
    /** Takes a device out now, for who waits for it. An error only where the hub still has it or cannot be asked. */
    fun takeOut(device: YoDevice) = try { takenOut(checkNotNull(client).takeOutDevice(device.number, device.createdAtMs)) }
        finally { devicesChanged() }
    @Volatile private var removalTold: String? = null
    /** The account's devices on their way out (Settings › Devices). */
    internal val removed by lazy {
        RemovedDevices(scope,
            take = { removal ->
                val origin = sessions.origin
                client?.let { c ->
                    withContext(Dispatchers.IO) {
                        try { c.takeOutDevice(removal.number, removal.createdAtMs) }
                        catch (e: YoException.Replaced) { ifReplaced(e, origin); null }
                    }
                }
            },
            read = { vault.read(RemovedDevices.KEY)?.decodeToString() },
            write = { saved -> if (saved == null) vault.delete(RemovedDevices.KEY) else vault.write(RemovedDevices.KEY, saved.encodeToByteArray()) },
            say = { failed, retry ->
                val text = notRemoved(context, failed, banner = true)
                removalTold?.takeIf { it != text }?.let(Problems::unsay)
                removalTold = text
                Problems.say(text, stays = true, retry)
            },
            unsay = { removalTold?.let(Problems::unsay); removalTold = null },
            wentOut = ::devicesChanged)
    }
    /** Names this device for the account's devices, kept in the vault (Oy spec 2.6). */
    fun nameThisDevice(name: String) = checkNotNull(client).setDeviceName(name)
    /** The ways back into the account (Oy spec 2.6); none without a vault. The cloud counts once its copy is written. */
    internal fun waysBack(): WaysBack? = client?.takeIf { it.hasVault() }?.let { c ->
        val own = ownCopyOpens()
        val status = c.backupStatus(own)
        val devices = if (status == YoBackupStatus.ONLY_THIS_DEVICE) runCatching { c.ownDevices().size }.getOrNull() else null
        WaysBack(c.vaultDoors(), status, ownDoor = vault.read("keychain-door")?.let(::keychainDoorId), devices = devices)
    }
    private fun ownDoor(c: YoClient) = vault.read("keychain-door")?.let { c.keychainDoorCurrent(it) } == true
    /** This phone's own cloud copy is there and opens the account: "On" in Security. */
    internal fun ownCopyOpens(): Boolean = client?.let { ownCopyOpens(state.value.backedUp, ownDoor(it), it.vaultEnforced()) } == true
    internal fun hasVault(): Boolean = client?.hasVault() == true
    internal fun vaultDoors(): List<YoVaultDoor> = client?.takeIf { it.hasVault() }?.vaultDoors().orEmpty()
    /** The doors after the hub's vault is read (another device may have added or removed a passkey); offline: the
     *  copy here. */
    internal suspend fun syncedVaultDoors(): List<YoVaultDoor> = accountTurn.withLock {
        client?.takeIf { it.hasVault() }?.let { c -> runCatching { c.vaultSync() }; showVault(c)
            // This phone's door may be gone since.
            if (state.value.cloudOpens != null) cloudOpens(c, ownCopyOpens(), settled = true, sure = true)
            c.vaultDoors() }.orEmpty()
    }
    /** `user`: the account the passkey was made for; a sign-out or another account meanwhile writes nothing. */
    internal suspend fun addPasskeyDoor(prf: ByteArray, credential: ByteArray, name: String, user: ByteArray) = accountTurn.withLock {
        val c = checkNotNull(client)
        check(c.userId().hexBytes().contentEquals(user))
        c.addPasskeyDoor(prf, credential, name)
        vault.delete(PASSKEY_PENDING)
        syncVaultPasskeyState(c)
    }
    /** The passkey just made, until its door is in (`addPasskeyDoor`) or it turned out to be none to use (null): tried
     *  again instead of making another, which would take its place. Android's sheet may outlive the session [origin]. */
    internal fun notePasskey(id: String?, origin: Long) {
        sessions.during(origin) { if (id == null) vault.delete(PASSKEY_PENDING) else vault.write(PASSKEY_PENDING, id.toByteArray()) }
    }
    internal fun pendingPasskey(): String? = vault.read(PASSKEY_PENDING)?.decodeToString()
    /** A passkey the account has that is no door of the vault yet: one of before the vault, which only the backup of
     *  before knows, or one made here and not tried to the end. */
    internal fun passkeyToConfirm(): Boolean = hasVault() && (vault.has(PASSKEY_PENDING) ||
        vault.has(PASSKEY_BEFORE) && vaultDoors().none { it.kind.toInt() == 2 })
    /** Asked before one is made (`RecoveryRules.asksForPasskey`): of what was before the vault this phone may know nothing. */
    internal fun asksForPasskey(): Boolean = RecoveryRules.asksForPasskey(passkeyToConfirm(), vault.has(PASSKEY_SETTLED))
    /** The passkey the account had already is a door now: none of before is left to be replaced. */
    internal fun settlePasskey(origin: Long) { sessions.during(origin) { vault.write(PASSKEY_SETTLED, byteArrayOf(1)) } }
    internal suspend fun removePasskeyDoor(id: ByteArray) = accountTurn.withLock {
        val c = checkNotNull(client)
        c.removePasskeyDoor(id)
        syncVaultPasskeyState(c)
    }
    internal suspend fun renamePasskeyDoor(id: ByteArray, name: String) = accountTurn.withLock {
        checkNotNull(client).renamePasskeyDoor(id, name)
    }
    private suspend fun syncVaultPasskeyState(c: YoClient) {
        val vaultHeld = c.hasVault()
        val hasPasskey = if (vaultHeld) c.vaultDoors().any { it.kind.toInt() == 2 } else passkeyBackup
        passkeyBackup = hasPasskey
        // One of before is none to confirm any more, also once the last is removed.
        if (vaultHeld && hasPasskey) vault.delete(PASSKEY_BEFORE)
        mutable.update { it.copy(recoveryPasskey = hasPasskey).showing(vaultHeld, c.vaultDoors()) }
        changes.withLock { persist() }
    }
    /** Whether the code still takes an answer; `Refused` 404 or 409: no. */
    fun checkLink(offer: YoLinkOffer) = checkNotNull(client).linkCheck(offer)
    /** After it the hub is asked for a while whether the device is there: it may still be refused, or never come. */
    fun approveDevice(offer: YoLinkOffer) {
        val c = checkNotNull(client)
        c.linkApprove(offer)
        joining?.cancel()
        joining = scope.launch(Dispatchers.IO) {
            for (pause in joinPauses()) {
                delay(pause)
                if (c !== client) return@launch
                try { if (tellOfDevice(c)) return@launch }
                catch (e: CancellationException) { throw e }
                catch (e: YoException) { if (e is YoException.Replaced || e is YoException.Closed) return@launch }
            }
        }
    }
    private var joining: Job? = null
    /** The bar "New Device Linked", once a device: found here first or told by the core (`DeviceAdded`). */
    private fun tellOfDevice(c: YoClient): Boolean {
        if (!c.deviceJoined() || c !== client) return false
        mutable.update { it.withDevice() }
        return true
    }
    /** Some Yos are missing here: said once, only in front, where it is seen; else with a later round. */
    private fun tellOfMissing(c: YoClient) {
        if (!inFront || c !== client) return
        if (try { c.takeMissed() } catch (_: YoException) { false }) sessions.ifNow(c) { mutable.update { it.copy(yosMissing = true) } }
    }
    fun yosMissingSeen() = mutable.update { it.copy(yosMissing = false) }
    fun dismissDeviceBanner() = mutable.update { it.copy(deviceAdded = false) }
    /** The account's services (Settings › Services): connected, connecting or disconnecting; null when they are not to be
     *  read, or another account's by now. */
    internal fun connectedServices(): List<ConnectedService>? = client?.let { c ->
        c.connections().mapNotNull { connectedService(it, c.connectedSinceMs(it.user)) }.takeIf { c === client }
    }
    /** Disconnect: the service is told, end-to-end encrypted, and forgets this account. */
    fun disconnectService(user: String) = checkNotNull(client).disconnectService(user)

    private val accountTurn = sessions.turn
    /** One vault step at a time: two at once could each save another keychain door. */
    private val vaultTurn = Any()
    /** Yos that did not go, by target (`unsent-yos`): the bar says "Not Sent · Tap to Retry" until a tap sent them; those
     *  without a network wait and go by themselves ([repeater]). */
    private val unsentYos = UnsentYos(vault, Reserve(java.io.File(context.noBackupFilesDir, "reserve")))
    /** Targets with media that did not go (`MediaQueue.unsent`), under the same lock. */
    private val mediaUnsent = mutableSetOf<String>()
    /** What nobody got: those bars say "Not Delivered" until the person decides. */
    private val undelivered = UndeliveredYos(sessions, vault)
    /** Every Yo from the tap to its end (`YoSends`): the core, the bar and the banner for it. */
    private val sends: YoSends<YoClient> = YoSends(sessions, unsentYos, scope, object : YoWays<YoClient> {
        override suspend fun send(client: YoClient, target: String, number: String) =
            (runCatching { undelivered.of(client) }.getOrNull() ?: throw NotNow()).sendNumbered(sendTarget(target), MessageKind.Yo, number, client)
        override fun has(client: YoClient, number: String) = runCatching { undelivered.of(client) }.getOrNull()?.hasTap(number, client) == true
        override val stopped get() = state.value.update
        override fun closed(client: YoClient) = client.isClosed()
        override fun coreWaits(client: YoClient, mine: Boolean): Boolean {
            if (client.waitingUnheld() == 0u && !mine && !client.isClosed()) Problems.resolve(ProductProblem.WAITING)
            return client.waiting() > 0u
        }
        override fun coreGoes(client: YoClient) = client.outboxGoes()
        override suspend fun deliver(client: YoClient) = absorb(client.deliver(), client)
        override suspend fun reopen(): Boolean = reopenClosed()
        override suspend fun replaced(began: Session<YoClient>) { signOut(replaced = true, only = began.id) }
        override fun first(friend: Friend) = friend.key !in state.value.lastSent
        override fun friend(target: String) = friendOf(target)
        override suspend fun went(friend: Friend, events: List<YoEvent>, began: Session<YoClient>, client: YoClient, said: (String) -> Unit) = sent(friend, events, began, client, said)
        override suspend fun after(error: Exception, began: Session<YoClient>) { if (!StorageFull.failed(error)) failed(error, began.id) }
        override fun slow(friend: Friend) = synchronized(listLock) {
            // As on iOS: what the bar says already of another stays.
            if (state.value.listRows[friend.key]?.noticeDeadline == null) present { notice(it, friend.key, copy(ProductText.SENDING), false) }
        }
        override fun says(friend: Friend, text: ProductText) = copy(text).also { showSent(friend, it) }
        override fun asks(target: String) = markUnsent(target)
        override fun banner(problem: ProductProblem, stays: Boolean) = Problems.report(problem, stays, ::retryNow)
        override fun bannerOver(problem: ProductProblem) = Problems.resolve(problem)
        override fun nobodyIn(group: Friend) { mutable.update { it.foundEmpty(group, leaving) } }
    })
    /** Its own, never waited for by the main thread: the core is asked under it. Taken before `Sessions.clearing`. */
    private val undeliveredLock = Any()
    private var undeliveredShown = emptySet<String>()
    private var list = YoList()
    private var listJob: Job? = null
    private val listLock = Any()
    private var orderSave: Job? = null
    private var displayedOrder=emptyList<String>()
    private val unseen = UnseenYos()
    private var unseenJob: Job? = null
    private fun now() = android.os.SystemClock.elapsedRealtime().toULong()
    /**
     * A row's clock runs while the row is seen, and it shows only in a fade (a received Yo). For a
     * row without one, scrolling it in or out of view changes nothing on screen: it keeps its old value, so the state
     * stays equal and neither the list nor the widget recomposes on every scroll.
     */
    private fun steadyRows(old: Map<String, ListRow>, rows: List<ListRow>) = rows.associate { row ->
        val previous = old[row.id]
        row.id to (previous?.takeIf {
            row.fadeElapsed == null && it.clockRunning != row.clockRunning &&
                it.copy(clockRunning = row.clockRunning) == row
        } ?: row)
    }
    private fun present(work: YoList.(ULong) -> ListSnapshot): Unit = synchronized(listLock) {
        val snapshot = list.work(now())
        val order=snapshot.rows.map { it.id }
        val orderChanged=order!=displayedOrder
        if(orderChanged) displayedOrder=order
        mutable.update { state ->
            // Merge by key with the latest source, retaining contacts added concurrently with this tick.
            val byKey=state.friends.associateBy { it.key }
            val ordered=if(orderChanged) state.friends.filter { it.key !in order }+order.mapNotNull(byKey::get) else state.friends
            state.copy(friends=ordered,listRows = steadyRows(state.listRows, snapshot.rows), lockedRow = snapshot.lockedRow,banner=snapshot.banner)
        }
        if(orderChanged) {
            orderSave?.cancel()
            val session=sessionId
            orderSave=scope.launch(Dispatchers.IO) {
                delay(150)
                changes.withLock { if(session==sessionId && client!=null && !state.value.loading) persist() }
            }
        }
        listJob?.cancel()
        listJob = snapshot.nextTick?.let { at -> scope.launch(Dispatchers.IO) {
            delay((at.toLong() - now().toLong()).coerceAtLeast(16))
            present { tick(it) }
        } }
        watchUnseen(snapshot.rows)
    }
    /** The bars on screen now: a second there, and their Yos were seen (`UnseenYos`). Under `listLock`. */
    private fun watchUnseen(rows: Collection<ListRow>) {
        val c = client ?: return
        if (unseen.isEmpty()) return
        // A bar's clock may run on in the background or under the camera; there nobody sees it. A request's bar has none.
        val onScreen = if (inFront && !cameraOn) viewed else emptySet()
        val running = rows.filter { it.id in onScreen && (it.clockRunning || it.request) }.map { it.id }.toSet()
        val look = unseen.onScreen(now().toLong(), state.value.friends.filter { it.key in running }.map { it.target }.toSet())
        if (look.changed) scope.launch(Dispatchers.IO) { done(c, look.done) }
        unseenJob?.cancel()
        unseenJob = look.next?.let { at -> scope.launch(Dispatchers.IO) {
            delay((at - now().toLong()).coerceAtLeast(16))
            present { tick(it) }
        } }
    }
    /** Seen, all at once: nothing of these bars waits for the next start any more, their notifications go, and so they do
     *  on this account's other devices (Sync Read, spec 3.2). Saved first: ended in between, the notification still there
     *  has the next opening do the rest (`resumed`). A bar with a Yo that came meanwhile is not done. */
    private suspend fun done(c: YoClient, targets: Set<String>) {
        saveList(c)
        if (c !== client) return
        val done = targets - unseen.targets()
        // One the summary alone names stands nowhere else: saved, it would be back in it after the process ended.
        if (notifications.clear(done)) saveList(c)
        markSeen(c, done)
    }
    /** `target` answered, or its photo opened (`through`: when it was sent), before its bar had its second. Before there
     *  is a client nothing happens: they stay unseen, not seen here alone. */
    private suspend fun doneBy(target: String, through: Long = Long.MAX_VALUE) {
        val c = client ?: return
        if (unseen.seen(target, through)) done(c, setOf(target))
    }
    /** From the notification itself: "Yo Back" or "Mark as read". */
    fun clearNotification(thread: String): Job = scope.launch(Dispatchers.IO) { notifications.clear(listOf(thread)) }
    /** Every number is up to date, and saved: whom the summary names now is not named again once it is cleared. */
    suspend fun notificationsSettled() { notifications.settled(); client?.let { saveList(it) } }
    /** The list saved for [c], none any more once it is signed out. A full phone says so and stops nothing. */
    private suspend fun saveList(c: YoClient) = changes.withLock {
        if (c === client) try { persist() } catch (e: java.io.IOException) { StorageFull.failed(e) }
    }
    /** What a process that ended had not shown yet: on the bars again, without a sound or a notification (`UnseenYos`). */
    private fun showUnseen() {
        val friends = state.value.friends.filter { !it.blocked }.associateBy { it.target }
        val yos = unseen.all().filter { it.target in friends && seen.kept(it.id) }
        if (yos.isEmpty()) return
        listFriends()
        val users = state.value.friends.mapNotNull { it.user }.toSet()
        // In one call: each hands back the whole list, and one per Yo kept the app from opening for up to a minute.
        present { time -> all(time, yos.flatMap { yo ->
            val friend = friends.getValue(yo.target)
            fun received(kind: ListKind) = ListChange.Received(friend.key, kind, yo.id, yo.user.takeIf { friend.group != null })
            listOfNotNull(strangerNamed(yo.user, yo.name, yo.user in users)) + List(yo.more) { received(ListKind.YO) } + received(yo.kind)
        }) }
    }
    private fun listFriends() {
        // Blocked, removed or left, here or on another device: their notification goes too.
        unseen.withoutBar(state.value.friends).forEach { target -> scope.launch(Dispatchers.IO) { doneBy(target) } }
        present { time ->
            friends(time, state.value.friends.map { ListFriend(it.key, it.name, it.request, it.group != null) })
            all(time, state.value.friends.mapNotNull { f -> f.user?.let { ListChange.SenderNamed(it, f.name) } })
        }
    }
    fun presentationUndo(friend: Friend, undo: UndoStack?) = present { time ->
        if(undo == null) tick(time) else sendStarted(time, friend.key, undo.kind,
            (undo.until-android.os.SystemClock.elapsedRealtime()).coerceAtLeast(0).toULong())
    }
    /** A video with no data: the bar says "Canceled", as an undo, and nothing is reported. */
    fun videoCanceled(friend: Friend) = present { notice(it, friend.key, copy(ProductText.CANCELED), false) }
    suspend fun cancelMedia(friend: Friend) { media.cancel(friend.target);present { sendUndone(it,friend.key) } }
    /** The bars on screen: none under Settings, a menu or the viewer. */
    @Volatile private var viewed = emptySet<String>()
    @Volatile private var cameraOn = false
    fun viewport(keys: List<String>) { viewed = keys.toSet(); present { rowsVisible(it, keys) } }
    fun camera(on: Boolean) { cameraOn = on; present { camera(it, on) } }
    fun recording(key: String?) = present { recording(it, key) }
    fun press(key: String, down: Boolean) = present { press(it, key, down) }
    private val seen = TakenIn()
    private val removedUsers = mutableSetOf<String>()
    /** Who came by what arrived since the start (iOS `arrivedUsers`): the storage may have a friend made on another device
     *  only a moment later, and a Yo from someone removed there is seen here. Under `changes`. */
    private val arrivedUsers = mutableSetOf<String>()
    @Volatile private var foreground = false
    /** Yo in front, taking touches (resumed): a Yo arriving now is seen on its bar, not notified. Leaving pauses at
     *  once, but the stop that ends `foreground` comes only after the switch's animation (up to 2 s measured): a Yo
     *  meanwhile went to the bar of an app no longer on screen, without a notification. */
    @Volatile private var inFront = false
    /** Nothing is before Yo. Lost as the recent apps open: on Android 16 Yo is told by the activity, on Android 13 only by the
     *  window's focus. The pause waits until Yo is swiped out of them, and Yo ends some 100 ms after it. */
    @Volatile private var onTop = false
    fun onTop(on: Boolean) { onTop = on; if (on) notePlanned = false else left() }
    fun resumed(on: Boolean) {
        inFront = on
        present { tick(it) }
        // A notification goes with its bar's Yos (`done`); here only those with none waiting: seen as the process ended.
        if (on) scope.launch(Dispatchers.IO) {
            state.first { !it.loading }
            val c = client ?: return@launch
            if (state.value.broken) return@launch
            notifications.clear(listOf(FALLBACK))
            (notifications.threads() - unseen.targets() - FALLBACK).takeIf { it.isNotEmpty() }?.let { done(c, it) }
        }
    }
    /** One inbox pass at a time, per session: a sign-out leaves the old client's long poll running until it ends
     *  (up to 25 s, `shutdown` does not cut it), and the next account's listener and pushes waited behind it. */
    @Volatile private var syncing = Mutex()
    private var listening: Job? = null
    /** A network came (back), Yo is in front again or "Offline" was tapped: the listener stops waiting out its pause
     *  ([InboxWaits]) and the queues retry at once. */
    private val online = kotlinx.coroutines.channels.Channel<Unit>(kotlinx.coroutines.channels.Channel.CONFLATED)
    /** Sends what waits in the core's outbox, and the Yos kept here, with the client that is open then. */
    private val repeater: Repeater get() = sends.repeater
    private var resuming: Job? = null
    val media = MediaQueue(context,vault, scope, { sessions.now }, { source, events -> absorb(events, source) }, { refreshMedia() }).also { queue ->
        queue.sendYo = { friend -> sessions.now?.let { sends.send(friend, it) } }
        queue.opened = { doneBy(it.target, it.at) }
        queue.unsent = { target, on -> synchronized(unsentYos) { if (on) mediaUnsent += target else mediaUnsent -= target }; markUnsent(target) }
        queue.waiting = { target, what -> state.value.friends.firstOrNull { it.target == target }?.let { showSent(it, copy(what)) } }
        // A photo for a group nobody else is in did not go and never will: the list asks to delete it, as after a Yo.
        queue.groupEmpty = { target ->
            state.value.friends.firstOrNull { it.target == target }?.let { friend ->
                showSent(friend, copy(ProductText.GROUP_EMPTY)); mutable.update { it.foundEmpty(friend, leaving) }
            }
        }
        queue.queued = { target -> client?.let { sentLater(target, it) } }
        queue.sent = { target, last, video ->
            state.value.friends.firstOrNull { it.target == target }?.let {
                // As a photo or video: sent while the camera is open, the bar keeps saying so until it closes (core).
                // The hub does not have it yet: it waits by itself, and the bar says "Waiting to Send", as for a Yo.
                val waits = if (last) client?.sendWaits(sendTarget(target)) else null
                if (waits != null) {
                    listFriends()
                    present { time -> notice(time, it.key, copy(waits.text), false) }
                } else if (last) showSent(it, kind = if (video) ListKind.VIDEO else ListKind.PHOTO)
                recordStat(it, true)
            }
            // One member's of a group may wait though another's went, or this one behind others for the same bar.
            client?.let { if (it.waiting() > 0u) noteWaiting(it) }
        }
    }
    init {
        runCatching {
            val networks = context.getSystemService(android.net.ConnectivityManager::class.java)
            // Started without a network: the callback says nothing until one comes.
            if (networks.activeNetwork == null) connection.hub.network(false)
            networks.registerDefaultNetworkCallback(object : android.net.ConnectivityManager.NetworkCallback() {
                    private var last: android.net.Network? = null
                    override fun onAvailable(network: android.net.Network) {
                        HubTrail.note?.invoke("network available")
                        // First: a request of the old connections that ends now says nothing about the hub.
                        connection.hub.network(true)
                        // Another network: connections of the one before cannot carry anything any more.
                        if (last != null && last != network) transport.networkChanged { online.trySend(Unit) }
                        last = network
                        online.trySend(Unit); repeater.now()
                        retryPushOff()
                        if (client != null && state.value.pendingInvite != null) command { consumeInvite() }
                        if (foreground && client != null) media.wake()
                        if (client != null) command { media.connected() }
                    }
                    override fun onLost(network: android.net.Network) {
                        HubTrail.note?.invoke("network lost")
                        last = null
                        connection.hub.network(false)
                        transport.networkLost()
                    }
                })
        }
    }
    fun start() = scope.launch(Dispatchers.IO) {
        // Made now: the hooks of its trail set, and an episode the last run was ended in reported.
        stuck.trail.note("repository started")
        scope.launch(Dispatchers.IO) { updateSenderWidgets(context, state) }
        // An action's problem in the banner, and gone from it again.
        scope.launch { Problems.text.collect { connection.show() } }
        scope.launch(Dispatchers.IO) {
            state.filter { !it.loading }.map { it.username to it.friends }.distinctUntilChanged().collect { (_, friends) ->
                syncShortcuts(context, friends)
                runCatching { YoWidget().drawAll(context, YoWidgetReceiver::class.java) }
            }
        }
        scope.launch {
            var previous=emptyMap<String,UndoStack>()
            media.undo.collect { stacks ->
                state.value.friends.forEach { f -> stacks[f.target]?.let { stack ->
                    if(stack != previous[f.target]) repeat((stack.count-(previous[f.target]?.count ?: 0)).coerceAtLeast(0)) {
                        presentationUndo(f,stack)
                    }
                } }
                previous=stacks
            }
        }
        try {
            scope.launch(Dispatchers.IO) { runCatching { crashes.flush() } }
            retryPushOff()
            // A process may have ended while viewing or normalizing media. Plain temporary files never survive a launch.
            clearTemporaryMedia()
            StorageFull.room = { context.noBackupFilesDir.hasRoom() }
            StorageFull.roomy = media::roomy
            StorageFull.again = { unsentYos.roomAgain(); unsentYos.keepRoom(); repeater.now(); online.trySend(Unit); media.wake(); command { remake() } }
            untilStorage(::storageWaits) { openAccount() }
        } catch (e: Exception) {
            mutable.update { it.cannotOpen(friendlyError(context,e), e) }
        }
    }
    /** This phone's storage is in the way of the account: said while it is, and tried again (`untilStorage`). */
    private fun storageWaits(e: Exception) {
        val full = StorageFull.failed(e) || !context.noBackupFilesDir.hasRoom()
        android.util.Log.w("Yo", "account not opened, its storage is in the way: ${YoWork.fallbackCode(e)}")
        // Open already: only what comes after it waits.
        if (client != null) mutable.update { it.copy(loading = false) }
        else mutable.update { it.storageInTheWay(if (full) productProblemText(ProductProblem.STORAGE_FULL, Words) else friendlyError(context, e)) }
    }
    /** Opens what is saved, or signs in from what is kept. Again from the start after the storage was in the way; an
     *  account open by then stays open. */
    private suspend fun openAccount() {
        val restored = client ?: run {
            // The one migration: an older install's sign-in is kept first (`migrate`), then its files go.
            try { migrate() } catch (e: YoException.Network) {
                mutable.update { it.copy(loading = false, updating = true) }
                if (foreground) keepResuming()
                return
            }
            val cached = vault.read("ui")?.let { JSONObject(String(it)) }
            cached?.optJSONArray("removed")?.let { array -> for (i in 0 until array.length()) removedUsers.add(array.getString(i)) }
            if (cached != null) mutable.update { it.copy(
                username = cached.stringOrNull("username"),
                friends = cached.optJSONArray("friends")?.objects()?.map(Friend::from).orEmpty(),
                byFriend=cached.longMap("byFriend"),lastSent=cached.longMap("lastSent"),lastReceived=cached.longMap("lastReceived"),
                secured = cached.optBoolean("secured"), leftHanded = cached.optBoolean("leftHanded"),
                recoverySaved = cached.optBoolean("recoverySaved", true), recoveryPasskey = cached.optBoolean("recoveryPasskey"),
                sent = cached.optLong("sent"), received = cached.optLong("received"),
                pendingInvite = cached.stringOrNull("invite"), appIcon = cached.stringOrNull("appIcon"),
                googleBackup = cached.optBoolean("googleBackup", true) && backupWanted(),
            ) }
            cached?.optJSONArray("counted")?.let { marks -> seen.restore(List(marks.length()) { marks.getString(it) }) }
            unseen.restore(cached?.optJSONArray("unseen")?.objects()?.map(UnseenYo::from).orEmpty())
            notifications.restore(cached?.optJSONObject("notified"))
            // An opt-out of before only in `ui`: kept where it outlives a sign-out.
            if (cached?.optBoolean("googleBackup", true) == false) vault.write("google-backup", byteArrayOf(0))
            if (cached == null) mutable.update { it.copy(googleBackup = backupWanted()) }
            val key = vault.read("state-key")
            val saved = if (file.exists()) {
                key ?: error(context.getString(R.string.ui_state_key_missing_use_your_recovery_key))
                val db = file.database(key)
                // A kept sign-in of `migrate` saved before the hub answered is finished by `finishMigration`.
                if (db.hasState() && (vault.read("migration") == null || db.registered())) {
                    openOrWait(db, key)?.also { stuck.trail.note("account opened") }
                } else null
            } else null
            if (saved != null) {
                vault.delete("migration"); vault.delete("migration-storage")
                pin(saved)
                // Before the client is there to sync (Yo opened meanwhile, `active`): one thread at a time shows Yos.
                loadUnsent()
                media.load()
                showUnseen()
                sessions.begin(saved)
            }
            saved
        }
        if (restored != null) {
            val restoredHasVault = restored.hasVault()
            val restoredPasskey = if (restoredHasVault) restored.vaultDoors().any { it.kind.toInt() == 2 } else null
            if (restoredPasskey != null) passkeyBackup = restoredPasskey
            mutable.update {
                // Signed in by the passkey from a backup without its key: there is no key here.
                val passkeyOnly = !restoredHasVault && it.secured && !vault.has("recovery")
                it.copy(
                    username = restored.username(),
                    recoverySaved = it.recoverySaved && !passkeyOnly,
                    recovery = vault.read("recovery")?.decodeToString(),
                    hasVault = restoredHasVault,
                    recoveryPasskey = restoredPasskey ?: (it.recoveryPasskey || passkeyOnly),
                ).showing(restoredHasVault, restored.vaultDoors())
            }
            absorb(restored.savedEvents(), restored)
            refresh(); showUndelivered()
            settleUnsent()
            refreshMedia()
            media.wake()
            command { remake() }
            repeater.ask()
            cleanupOwnDevice(restored)
            removed.open(restored.userId())
            scope.launch(Dispatchers.IO) {
                vaultStep(restored)
                // A key made here that the hub does not have yet (shared, perhaps): saved, if none can be replaced. In
                // any doubt nothing happens until the next start; the red dot stays, the person may never have seen it.
                // Before the Google item, which may take its time.
                runCatching { saveRecovery(null, rescue = restored) }
                syncItem()
            }
        } else if (state.value.username != null) error(context.getString(R.string.ui_account_state_missing_use_your_recovery_key))
        // The automatic sign-in (iOS: from the iCloud Keychain): an old install's kept sign-in, else the synced item.
        if (restored == null && !finishMigration()) {
            val unmarked = !settleSynced()
            val item = runCatching { synced.read() }.getOrNull()
            if (SyncedAccountRules.signsIn(item, vault.read("left"), unmarked)) runCatching { signIn(item!!) }.onFailure {
                // Cancelled on the page of a full account: not tried by itself again. The Sign In card still has it.
                if (it is ReplacementCancelled) vault.write("left", item!!.userId)
                if (client == null && storageInTheWay(it)) throw it
            }
        }
        if (client == null) replacedNote.text(context)?.let { text -> mutable.update { it.copy(error = text) } }
        mutable.update { it.copy(loading = false, waiting = null, storageWaits = false) }
        StorageFull.written()
        if (foreground) {
            if (client != null) Push.register(context)
            listen()
            if (state.value.updating) keepResuming()
        }
        readInstallReferrer()
        consumeInvite()
    }
    /**
     * The saved account. A registration the hub has not answered yet waits for the hub, which the page says
     * (`AppState.waiting`): "Can't open your account" would have a new account signed out and its name lost. Null: a link
     * or a sign-in that never came through; the core let it go, and nobody is signed in here.
     */
    private suspend fun openOrWait(db: StateDb, key: ByteArray): YoClient? {
        var pause = 2_000L
        while (true) {
            try { return YoClient.openDb(transport, db, key, false, null).also { mutable.update { it.copy(loading = true, waiting = null) } } }
            catch (e: YoException) {
                if (!db.hasState()) { mutable.update { it.copy(loading = true, waiting = null) }; return null }
                if (!uniffi.yo.retryLater(e) || db.registered()) throw e
                val why = if (e is YoException.Network || e is YoException.Refused && e.status.toInt() != 426) context.getString(R.string.waiting_for_hub) else friendlyError(context, e)
                mutable.update { it.copy(loading = false, waiting = why) }
            }
            delay(pause); pause = (pause * 2).coerceAtMost(15_000L)
        }
    }
    /**
     * An older install (state files of before the current schema): its sign-in (username, account key from the item
     * of then or its state, recovery key) is kept in the vault, then the old files and vault entries go. Throws
     * `Network` while the old state is not readable now; nothing is deleted then.
     */
    private fun migrate() {
        if (!file.hasOld()) return
        var found = vault.read("migration") != null
        if (!found) {
            val username = vault.read("ui")?.let { JSONObject(String(it)).stringOrNull("username") }
            val identity = file.legacy(vault.read("state-key"))
            pendingSignIn(username, identity, vault.read("recovery")?.decodeToString())?.let { item ->
                identity?.storageKey?.let { vault.write("migration-storage", it) }
                vault.write("migration", syncedItemEncode(item))
                found = true
            }
        }
        vault.clear()
        // Its sign-in is kept: gone. None was found in them: aside, whole.
        if (found) file.deleteOld() else file.setOldAside()
    }

    /**
     * Signs the kept sign-in of `migrate` in; it is removed only once the hub answered. Not reachable: kept, "Yo is
     * updating…", tried again in the foreground. True while there was one.
     */
    private suspend fun finishMigration(): Boolean {
        val kept = vault.read("migration")?.let(::syncedItemDecode) ?: return false
        try {
            mutable.update { it.copy(updating = true) }
            if (kept.accountKey.isEmpty()) restore(checkNotNull(kept.recoveryKey))
            else signIn(checkNotNull(syncedItemUpgraded(kept)), vault.read("migration-storage"))
        } catch (_: ReplacementCancelled) {
            mutable.update { it.copy(updating = false) }
            return true
        } catch (e: CancellationException) { throw e } catch (e: Exception) {
            // Kept, and gone on with once there is room (`untilStorage`).
            if (client == null && storageInTheWay(e)) throw e
            // Not signed in: offline or the hub busy for now (`retryLater`, as iOS), kept for later; refused for good
            // (account gone, name another's), signed out as an old install without a key. Signed in and a later
            // step failed: done all the same.
            if (client == null && keepsPendingSignIn(e)) return true
            if (client == null) mutable.update { it.copy(error = friendlyError(context, e)) }
        }
        vault.delete("migration"); vault.delete("migration-storage")
        mutable.update { it.copy(updating = false) }
        return true
    }

    /**
     * "Yo is updating…" tried again by itself while the app is in the foreground, 2 s … 60 s apart, until it is done:
     * offline or a busy hub at the first start never leaves the spinner standing.
     */
    private fun keepResuming() {
        if (resuming?.isActive == true) return
        resuming = scope.launch(Dispatchers.IO) {
            var pause = 2_000L
            while (isActive && foreground && state.value.updating) {
                try { untilStorage(::storageWaits) { resumeUpdate() } } catch (e: CancellationException) { throw e } catch (e: Exception) {
                    mutable.update { it.copy(error = friendlyError(context, e)) }
                }
                if (!state.value.updating) break
                delay(pause); pause = (pause * 2).coerceAtMost(60_000L)
            }
        }
    }

    /** The update tried again in the foreground: the old files, then the kept sign-in. */
    private suspend fun resumeUpdate() {
        try { migrate() } catch (e: YoException.Network) { return }
        if (!finishMigration()) mutable.update { it.copy(updating = false) }
        mutable.update { it.copy(waiting = null, storageWaits = false) }
        if (client != null) { listen(); Push.register(context) }
    }

    /**
     * A sign-out or deletion that did not reach Block Store yet (`synced-pending`: "signedOut|delete <user id>"),
     * made now. True when none is left; until then no automatic sign-in.
     */
    private fun settleSynced(): Boolean {
        val (change, user) = vault.read("synced-pending")?.decodeToString()?.split(" ") ?: return true
        return runCatching {
            val item = synced.read()
            if (item != null && item.userId.hex().equals(user, ignoreCase = true)) {
                if (change == "delete") synced.delete() else synced.write(item.copy(signedOut = true), backupWanted())
            }
            vault.delete("synced-pending")
        }.isSuccess
    }

    private fun pin(c: YoClient) {
        c.setTrustRoots(Hub.roots.map(::decodeUrl))
        c.setZkParams(decodeUrl(Hub.groupParams))
        scope.launch(Dispatchers.IO) { Attestation.check(context, c) }
    }
    /** Orders the saves of the UI vault by themselves, apart from `changes`: a save (~15-30 ms, encrypted) after a send
     *  held an arriving Yo off its bar. Each writes the newest state when its turn comes. */
    private val saving = Mutex()
    private suspend fun persist() = saving.withLock {
        val counted = seen.marks() // before the state: what is marked is in it
        val s = state.value
        vault.write("ui", JSONObject().put("username", s.username).put("friends", JSONArray(s.friends.map { it.json() }))
            .put("byFriend",JSONObject(s.byFriend)).put("lastSent",JSONObject(s.lastSent)).put("lastReceived",JSONObject(s.lastReceived))
            .put("appIcon", s.appIcon).put("secured", s.secured).put("leftHanded", s.leftHanded)
            .put("recoverySaved", s.recoverySaved).put("recoveryPasskey", s.recoveryPasskey)
            .put("sent", s.sent).put("received", s.received).put("invite", s.pendingInvite).put("removed", JSONArray(removedUsers.toList()))
            .put("googleBackup", s.googleBackup)
            .put("unseen", s.friends.map { it.target }.toSet().let { on -> JSONArray(unseen.all().filter { it.target in on }.map { it.json() }) })
            .put("notified", notifications.save()).put("counted", JSONArray(counted))
            .toString().toByteArray())
    }
    /**
     * The client closed under the app (its state written by another client of this account meanwhile, or gone: every
     * step fails with `Closed`): opened again from the state as it is now, as iOS's `AccountStore.reopenClosed`, in the
     * account's turn (a sign-out or sign-in meanwhile wins). Only the same account: another one on the state is an
     * account's change, not a reopening. True when a working client is there; false: the `Closed` is a problem.
     * (`Closed` comes only from a closed client: with the current one open, it was an older client's, opened again.)
     */
    private suspend fun reopenClosed(): Boolean = accountTurn.withLock {
        val closed = client ?: return@withLock false
        if (!closed.isClosed()) return@withLock true
        val key = vault.read("state-key") ?: return@withLock false
        val db = runCatching { file.database(key) }.getOrNull()?.takeIf { runCatching { it.hasState() }.getOrDefault(false) }
            ?: return@withLock false
        val opened = runCatching { YoClient.openDb(transport, db, key, false, null) }.getOrNull() ?: return@withLock false
        if (opened.userId() != closed.userId()) { opened.shutdown(); return@withLock false }
        pin(opened); sessions.reopened(opened); repeater.now()
        true
    }
    /** A user action: what the hub did not do goes to the banner (`Problems`); this phone's own words to the snackbar,
     *  and before sign-in everything to the onboarding note. [origin]: the session it is an action of (`Sessions.origin`). */
    fun command(origin: Long = sessions.origin, work: suspend Repository.() -> Unit) = scope.launch(Dispatchers.IO) {
        try { work() } catch (e: CancellationException) { throw e } catch (e: Exception) { failed(e, origin) }
    }
    /** A page's own action failed with [e] in the session [origin]: a `410` signs that one out. The page says the rest. */
    fun ifReplaced(e: Exception, origin: Long) { if (e is YoException.Replaced) command(origin) { throw e } }
    private suspend fun failed(e: Exception, origin: Long) {
        if (signInCancelled || ofAccountBefore(e, sessions.isOver(origin))) return
        // A client closed under the app (its state written by another client meanwhile): opened again, no problem then.
        if (e is YoException.Closed && reopenClosed()) return
        if (e is YoException.Replaced) return signOut(replaced = true, only = origin)
        fun tell() = if (client != null && (e is YoException || e is java.io.IOException)) Problems.report(e)
            else mutable.update { it.copy(error = friendlyError(context,e)) }
        if (ofAccountBefore(e, over = true)) sessions.during(origin, ::tell) else tell()
    }
    /** The account's contacts and settings to the hub; one not taken is said, and a tap on the banner tries again. */
    private fun store(c: YoClient) {
        try { c.writeStorage() } catch (e: Exception) {
            if (e is YoException.Replaced) throw e
            sessions.ifNow(c) { Problems.report(e) { command { client?.writeStorage() } } }
        }
    }
    private fun registrationKey(name: String) = "registration-" + usernameSkeleton(name).toByteArray().sha256Hex()
    /** This phone keeps the key of its own interrupted sign-up for [name]: the hub's "taken" is this phone's. */
    fun ownsPendingRegistration(name: String): Boolean = runCatching { vault.has(registrationKey(name)) }.getOrDefault(false)
    suspend fun register(name: String, attest: YoAttest? = null) = accountTurn.withLock {
        check(client == null); cancelled = false
        mutable.update { it.copy(busy = true) }
        try {
            require(usernameValid(name)) { context.getString(R.string.valid_name) }
            val pendingName = registrationKey(name)
            val secret = vault.secret(pendingName)
            val c = registerCore(name, secret, attest, new = true)
            pin(c); sessions.begin(c); vault.delete("left")
            mutable.update { it.copy(username = c.username() ?: name, friends = emptyList(), broken = false) }
            persist(); vault.delete(pendingName)
            vault.write(PASSKEY_NONE, byteArrayOf(1)) // a new account has none
            // YoGPT is there from the start, stored with the account so a restore knows its name.
            runCatching { add("YoGPT", yo = false) }
            syncItemOnceHeard()
            refresh(); consumeInvite(); listen(); Push.register(context)
        } finally { mutable.update { it.copy(busy = false) } }
    }
    suspend fun restore(codeText: String) = accountTurn.withLock {
        check(client == null); cancelled = false
        mutable.update { it.copy(busy = true) }
        try {
            val code = recoveryKeyParse(codeText) ?: recoveryKeyParse(codeText.lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.takeLast(64))
                ?: error(context.getString(R.string.ui_that_doesn_t_match_a_recovery_key_check_it_and_try_again))
            if (restoreThroughDoor(YoDoorSecret.RecoveryKey(code))) return@withLock
            val opened = openBackup(signInTransport(), null, YoDoor.RecoveryKey(code)) ?: error(context.getString(R.string.ui_we_couldn_t_find_your_account_check_your_recovery_key))
            restoreBackup(opened, code)
        } finally { mutable.update { it.copy(busy = false) } }
    }

    internal suspend fun restorePasskey(answer: Passkeys.Answer) = accountTurn.withLock {
        check(client == null); cancelled = false
        mutable.update { it.copy(busy = true) }
        try {
            if (restoreThroughDoor(YoDoorSecret.Passkey(answer.prf))) return@withLock
            val opened = openBackup(signInTransport(), answer.user, YoDoor.Passkey(answer.prf))
                ?: error(context.getString(R.string.no_passkey))
            restoreBackup(opened, null)
        } finally { mutable.update { it.copy(busy = false) } }
    }

    /** The account item Block Store holds, for the Sign In card; none when there is none or Block Store did not answer. */
    suspend fun savedAccount(): SyncedItem? = withContext(Dispatchers.IO) { runCatching { synced.read() }.getOrNull() }

    /** The Sign In card's account tapped: also one signed out here (iOS: `restore(synced:)` clears `left`). */
    suspend fun signInSaved(item: SyncedItem) {
        signIn(item)
        vault.delete("left")
    }

    private class ReplacementCancelled : CancellationException()
    internal class Replacement(val devices: List<YoDevice>, internal val choice: CompletableDeferred<UByte?>)
    private val pendingReplacement = MutableStateFlow<Replacement?>(null)
    internal val replacement = pendingReplacement.asStateFlow()

    /**
     * Signs up, or an account of before in by its key. The key stays out of the Google item until the hub said that the
     * old path still holds (`vaultHeard`), noted before anything can break off. With the old path off the vault is made
     * first, then its door goes in (`syncItemOnceHeard`); until then the item there stays, the way back should this phone
     * be lost now.
     */
    private suspend fun registerCore(name: String, account: ByteArray, attest: YoAttest? = null,
        replace: UByte? = null, seed: ByteArray? = null, storageKey: ByteArray? = null, new: Boolean = false): YoClient {
        if (cancelled) throw CancellationException()
        val key = vault.secret("state-key")
        vault.write("vault-mode-due", byteArrayOf(1))
        var number = replace
        val line = if (new) signUpLine("register") else null
        val transport = SignInTransport(line ?: transport) { signInCancelled }
        while (true) {
            try {
                val db = file.database(key)
                line?.start()
                // After DeviceLimit: the saved registration finishes in place of the device the owner picked.
                val c = number?.let { YoClient.registerReplacingDb(transport, db, key, null, account, it) }
                    ?: YoClient.registerUsernameDb(transport, db, key, null, name, account,
                        seed, storageKey, null, 0u, "", attest)
                line?.done()
                recordRegistration(c)
                replacedNote.over()
                return c
            } catch (limit: YoException.DeviceLimit) { number = chosenToGo(limit) }
        }
    }

    /** The account's devices shown, for the person to choose the one that goes for this phone. */
    private suspend fun chosenToGo(limit: YoException.DeviceLimit): UByte {
        val request = Replacement(limit.devices, CompletableDeferred())
        pendingReplacement.value = request
        try { return request.choice.await() ?: throw ReplacementCancelled() }
        finally { pendingReplacement.value = null }
    }

    /** The person cancelled the sign-in under way: what it ends with is not told. */
    @Volatile private var cancelled = false
    val signInCancelled get() = cancelled && client == null
    /** For one sign-in, and for the client it makes: nothing new goes out once it is cancelled. */
    private fun signInTransport() = SignInTransport(transport) { signInCancelled }

    /** The person's Cancel while Yo signs in: the core tries no more, and what is saved of it goes. An answer already on
     *  its way still counts: then the account is signed in. Nothing under way: nothing. */
    fun cancelSignIn() {
        if (client != null || !accountTurn.isLocked) return
        cancelled = true
        scope.launch(Dispatchers.IO) {
            runCatching { vault.read("state-key")?.let { file.database(it).stopTrying() } }
        }
        cancelRegistration()
    }

    /** Cancel: a registration saved but not answered goes, then its device at the hub if it got there (asked once). An
     *  account signed in stays. */
    fun cancelRegistration() {
        scope.launch(Dispatchers.IO) {
            val givenUp = accountTurn.withLock {
                val key = vault.read("state-key").takeIf { client == null && file.exists() } ?: return@withLock null
                runCatching { file.database(key).giveUpRegistration(transport, key) }.getOrNull()
            }
            runCatching { givenUp?.use { it.leave() } }
        }
    }

    private suspend fun restoreBackup(opened: YoOpenedBackup, typedCode: String?) {
        val sealed = JSONObject(opened.sealed.decodeToString())
        val account = sealed.getJSONObject("account")
        val c = registerCore(account.getString("username"), decode(account.getString("accountKey")))
        pin(c); sessions.begin(c); vault.delete("left")
        val same = c.userId().hexBytes().contentEquals(decode(account.getString("userID")))
        val recovered = if (same) sealed.stringOrNull("code") ?: typedCode else null
        if (recovered != null) vault.write("recovery", recovered.toByteArray())
        // Through the passkey a backup may come without its key: then only the passkey is the way back.
        passkeyBackup = same && opened.record.byPasskey.isNotEmpty() && opened.record.authPasskey.isNotEmpty()
        mutable.update { it.copy(username = c.username(), secured = same, recovery = recovered, recoverySaved = !same || recovered != null,
            recoveryPasskey = passkeyBackup, broken = false, friends = emptyList()) }
        persist(); refresh(); consumeInvite(); listen(); Push.register(context)
        syncItemOnceHeard()
    }

    suspend fun link(linked: YoLinked, replace: UByte?) {
        // Linked by v2 into an account with a vault (Oy spec 2.5, 2.6): the device takes its place in the vault itself.
        if (linked.vault != null) return linkIntoVault(linked)
        val item = SyncedItem(linked.username, byteArrayOf(), linked.accountSecret, false, false, false, false,
            null, null, syncedItemVersion(), null)
        signIn(item, linked.legacyStorageKey, replace)
        vault.delete("left")
    }

    private suspend fun linkIntoVault(linked: YoLinked) = accountTurn.withLock {
        check(client == null); cancelled = false
        val key = vault.secret("state-key")
        vault.delete("keychain-door"); vault.write("vault-mode-due", byteArrayOf(1))
        val c = YoClient.registerLinkedDb(signInTransport(), file.database(key), key, null, linked, 0u, "")
        recordRegistration(c)
        pin(c); sessions.begin(c); vault.delete("left"); replacedNote.over()
        // Gone on with after a lost answer, it has the vault only later: the door is made then (`vaultStepOnline`).
        vaultHeard(c); runCatching { keepDoor(c) }
        // The recovery key is the person's alone with the vault, on no phone (issue #20): its door says there is one.
        val doors = c.vaultDoors()
        passkeyBackup = doors.any { it.kind.toInt() == 2 }
        mutable.update { it.copy(username = c.username() ?: linked.username, secured = doors.any { d -> d.kind.toInt() == 1 },
            recovery = null, recoverySaved = false, recoveryPasskey = passkeyBackup, broken = false,
            friends = emptyList()).showing(c.hasVault(), doors) }
        persist(); refresh(); consumeInvite(); listen(); Push.register(context)
        syncItem()
    }

    /**
     * Signs in with the synced item's account key, as iOS does with its iCloud Keychain item (`storageKey`: an old
     * install's, its storage still sealed under it). The item's backup counts only for the account it was made for: a
     * name registered anew after a deletion is another account (a kept sign-in of `migrate` names none).
     */
    private suspend fun signIn(item: SyncedItem, storageKey: ByteArray? = null, replace: UByte? = null) = accountTurn.withLock {
        check(client == null); cancelled = false
        // The item of an account with a vault holds its keychain door, never the account key (Oy spec 2.6).
        syncedItemDoor(item)?.let { door ->
            vault.write("keychain-door", door)
            if (!restoreThroughDoor(YoDoorSecret.Keychain(door))) {
                error(context.getString(R.string.ui_account_state_missing_use_your_recovery_key))
            }
            return@withLock
        }
        val c = registerCore(item.username, item.accountKey, replace = replace, seed = item.legacySeed, storageKey = storageKey)
        pin(c); sessions.begin(c)
        val same = item.userId.isEmpty() || c.userId().hexBytes().contentEquals(item.userId)
        val code = item.recoveryKey.takeIf { same }
        passkeyBackup = same && item.byPasskey
        if (code != null) vault.write("recovery", code.toByteArray()) else vault.delete("recovery")
        mutable.update { it.copy(username = c.username() ?: item.username, secured = code != null,
            // It came along, nobody saw it here: not saved until it is shown (an update keeps what was known).
            recoveryPasskey = passkeyBackup,
            recovery = code, recoverySaved = code == null || it.updating && it.recoverySaved, broken = false, friends = emptyList()) }
        persist(); refresh(); consumeInvite(); listen(); Push.register(context)
        syncItemOnceHeard()
    }

    /**
     * A new phone through the vault's door (Oy spec 2.6); false: the hub has no such door (an account from before the
     * vault, or a hub without it), and the backup of before is asked. Not through the keychain: a keychain door of its
     * own (`keepDoor`; broken off, at the next step: none kept here is the note).
     */
    private suspend fun restoreThroughDoor(door: YoDoorSecret): Boolean {
        val key = vault.secret("state-key")
        // The account key stays out of the Google item until the hub said that the old path still holds (`vaultHeard`).
        vault.write("vault-mode-due", byteArrayOf(1))
        val transport = signInTransport()
        val c = try {
            throughDoor(chooses = door !is YoDoorSecret.Keychain, chosen = ::chosenToGo) { number ->
                val db = file.database(key)
                if (number == null) YoClient.registerThroughDoorDb(transport, db, key, null, door, 0u, "")
                else YoClient.registerThroughDoorReplacingDb(transport, db, key, null, door, 0u, "", number)
            }
        } catch (_: YoException.NotOnYo) { vault.delete("vault-mode-due"); return false }
        recordRegistration(c)
        pin(c); sessions.begin(c); vault.delete("left"); replacedNote.over()
        vaultHeard(c)
        if (door !is YoDoorSecret.Keychain) runCatching { keepDoor(c) }
        // A recovery key typed in is not kept (issue #20): with the vault it is the person's alone.
        vault.delete("recovery"); vault.delete("recovery-pending")
        val doors = c.vaultDoors()
        passkeyBackup = doors.any { it.kind.toInt() == 2 }
        mutable.update { it.copy(username = c.username(), secured = doors.any { d -> d.kind.toInt() == 1 }, recovery = null,
            recoverySaved = door is YoDoorSecret.RecoveryKey, recoveryPasskey = passkeyBackup, broken = false,
            friends = emptyList()).showing(c.hasVault(), doors) }
        persist(); refresh(); consumeInvite(); listen(); Push.register(context)
        syncItem()
        return true
    }

    /**
     * The vault at each opening (Oy spec 2.6): the one-time migration where the hub offers it (elsewhere `NotOffered`,
     * nothing changes), then keeping up. The synced item holds the keychain door in place of the account key only once
     * the core checked the vault at the hub (`syncItem`).
     */
    private fun vaultStep(c: YoClient) = synchronized(vaultTurn) {
        forgetRecoveryOnceVaulted(c)
        try { vaultStepOnline(c) } finally { forgetRecoveryOnceVaulted(c) }
    }

    /**
     * The recovery key kept here before the vault (for its migration): gone once this device holds the vault, which
     * needs only its door's public half (issue #20), before and after anything goes to the hub (a migration just made
     * whose sync then failed too); from the Google item too (`syncItem`). The person's alone, shown once when made.
     */
    private fun forgetRecoveryOnceVaulted(c: YoClient) {
        if (c !== client || !runCatching { c.hasVault() }.getOrDefault(false)) return
        // The vault held here, whatever the hub said: the screens follow it (doors as this device holds them).
        if (!state.value.hasVault) runCatching { showVault(c) }
        // The Google item may still hold it: written again until it no longer does (`syncItem`; with the old path off
        // that needs the current keychain door, so it waits for it).
        // One the hub never had stays until it is saved (the start's rescue, its screen): someone may hold it.
        val due = sessions.ifNow(c) {
            if (vault.read("recovery") == null && (unsavedRecovery() || vault.read("recovery-pending") == null))
                vault.read("recovery-item-due") != null
            else {
                vault.write("recovery-item-due", byteArrayOf(1))
                vault.delete("recovery"); vault.delete("recovery-pending")
                mutable.update { it.copy(recovery = null) }
                true
            }
        }
        if (due == true) runCatching { syncItem(settled = false) }
    }

    /** A passkey only this phone knows of before the vault is here, which does not take it over. */
    private fun noteBeforeVault(c: YoClient) {
        if (c.hasVault()) return
        sessions.ifNow(c) {
            if (state.value.recoveryPasskey || passkeyBackup) {
                vault.write(PASSKEY_BEFORE, byteArrayOf(1)); vault.delete(PASSKEY_NONE)
            } else vault.delete(PASSKEY_BEFORE)
        }
    }

    /** The vault's note that the person has the recovery key, made up for where it is missing (`RecoveryRules.confirms`). */
    private fun confirmSavedKey(c: YoClient) {
        val key = c.vaultDoors().firstOrNull { it.kind.toInt() == 1 } ?: return
        if (RecoveryRules.confirms(key.confirmed, key.id, vault.read(KEY_CONFIRMING))) c.confirmDoor(1u)
    }

    /** The person has the vault's recovery key: typed, it is noted there; none is made. False: it is not that one. */
    internal suspend fun confirmRecoveryKey(typed: String): Boolean = accountTurn.withLock {
        val c = checkNotNull(client)
        val key = parsedRecoveryKey(typed) ?: return@withLock false
        c.vaultSync()
        if (!c.recoveryKeyDoorCurrent(key)) { showVault(c); return@withLock false }
        c.confirmDoor(1u)
        showVault(c)
        true
    }

    /** The screens follow the vault [c] holds, while it is the one signed in. */
    private fun showVault(c: YoClient) {
        val doors = c.vaultDoors()
        val hasPasskey = doors.any { it.kind.toInt() == 2 }
        sessions.ifNow(c) {
            passkeyBackup = hasPasskey
            if (hasPasskey) vault.delete(PASSKEY_BEFORE)
            mutable.update { it.showing(true, doors) }
        }
    }

    /**
     * This phone's keychain door (Oy spec 2.6), its own beside the other devices': the one kept here (or in the Google
     * item) while it opens the vault, else a new one (never made for want of an answer, or replaced by an app of
     * before). Kept here, on this phone alone, until a sign-out: none here is one never made, not one taken out.
     * Throws when the Google item could not be read: it may hold a door, so none is made; the next step asks again.
     */
    private fun keepDoor(c: YoClient): Unit = synchronized(vaultTurn) {
        if (c !== client || !c.hasVault()) return
        val kept = vault.read("keychain-door")
        // No Google item to go into: only the migration's.
        if (BuildConfig.FLOSS && kept == null) return
        val held = SyncedAccountRules.doors(kept, kept?.let(c::keychainDoorCurrent) == true) {
            if (BuildConfig.FLOSS) null
            else synced.read()?.takeIf { it.userId.contentEquals(c.userId().hexBytes()) }?.let(::syncedItemDoor)
        }
        val door = c.keychainDoor(held)
        // Signed out meanwhile: nothing of it is the next account's.
        sessions.ifNow(c) { if (!door.contentEquals(kept)) vault.write("keychain-door", door) } ?: return
        c.keychainDoorSaved()
    }

    /** The hub's mode and group-send flag for this build (`/.well-known/yo-hub`): not shown (an older build, or
     *  paused), the dry run (the account key stays the Google item's), or the old path off. Not answered: the last
     *  saved values stay. Off, but not noted by the core now: the account key stays out until it is (`vault-mode-due`). */
    private fun vaultHeard(c: YoClient, force: Boolean = false) {
        val heard = hubFeatures(force) ?: return
        if (c !== client) return
        runCatching { c.setGroupSend(heard.groupSend) }
        val mode = heard.vault
        // Noted already before a sign-in: not written again, a full disk would end it with the device registered.
        if (mode == YoVaultMode.ENFORCED && !c.inVault() && !vault.has("vault-mode-due")) {
            sessions.ifNow(c) { vault.write("vault-mode-due", byteArrayOf(1)) }
        }
        if (mode != YoVaultMode.NOT_SHOWN && runCatching { c.setVaultMode(mode) }.isFailure) return
        sessions.ifNow(c) { vault.delete("vault-mode-due") }
    }

    private fun vaultStepOnline(c: YoClient) {
        runCatching {
            noteBeforeVault(c)
            vaultHeard(c)
            // Only the passkey opens the backup of before, and no vault takes that door over: none is made until there is
            // a recovery key again.
            val passkeyOnly = !c.hasVault() && state.value.secured && !vault.has("recovery")
            val made = if (passkeyOnly) null else c.migrateToVault(vault.read("recovery")?.decodeToString())
            // Kept here first (`syncItem` writes it into the Google item once the old path is off); handed out again
            // at the next start until saved.
            if (made is YoMigrated.Made) {
                // Signed out meanwhile: nothing of it is the next account's.
                sessions.ifNow(c) { vault.write("keychain-door", made.keychain) } ?: return
                c.keychainDoorSaved()
            }
            c.vaultSync()
            if (c === client && c.hasVault()) {
                val before = vault.read("keychain-door")
                runCatching { keepDoor(c) }
                if (vault.read("keychain-door")?.contentEquals(before) == false) syncItem(settled = false)
                runCatching { confirmSavedKey(c) }
                if (vault.has(PASSKEY_NONE)) {
                    val devices = if (made is YoMigrated.Made) runCatching { c.ownDevices().size }.getOrNull() else null
                    sessions.ifNow(c) {
                        if (RecoveryRules.noPasskeyBefore(vault.has(PASSKEY_NONE), made is YoMigrated.Made, devices)) settlePasskey(sessionId)
                        vault.delete(PASSKEY_NONE)
                    }
                }
                showVault(c)
            }
        }
    }

    /** The synced item for this account now: its key, the recovery key and how the backup opens. [settled]: the vault's
     *  step is through, so a copy that is not there now is none; before, its door may be about to come (`cloudOpens`). */
    private fun syncItem(settled: Boolean = true) {
        val c = client ?: return
        if (BuildConfig.FLOSS) { cloudOpens(c, false, settled, sure = true); return }
        // With the vault the recovery key is in no item (issue #20); the item still says there is one.
        val vaulted = c.hasVault()
        // Not one still to be saved, made for its screen where only the passkey opens the backup.
        val code = state.value.recovery.takeIf { state.value.secured && !vaulted && vault.has("recovery") }
        val byCode = code != null || (vaulted && state.value.secured)
        val item = SyncedItem(c.username() ?: state.value.username.orEmpty(), c.userId().hexBytes(), c.accountSecret(),
            passkeyBackup, byCode, byCode, passkeyBackup, code, null, syncedItemVersion(), null)
        // With the vault, once the old path is off: the keychain door's secret in place of the account key and the
        // recovery key (Oy spec 2.6), while it is the vault's door. In the dry run the item stays as before.
        val enforcedVault = c.hasVault() && c.vaultEnforced()
        val door = vault.read("keychain-door")?.takeIf { enforcedVault && c.keychainDoorCurrent(it) }
        val read = runCatching { synced.read() }
        val stored = read.getOrNull()?.takeIf { it.userId.contentEquals(item.userId) }
        // Not read is not none: a door may be there, and the account key never goes over one.
        val storedIsDoor = read.isFailure || stored?.let(::syncedItemDoor) != null
        val written = SyncedAccountRules.toWrite(item, door?.let { syncedItemWithDoor(item, it) }, stored,
            storedIsDoor, c.inVault() || vault.has("vault-mode-due"), state.value.googleBackup)
        // Signed out while it was put together: it may hold what is the next account's.
        if (c !== client) return
        val writing = if (written == null) null else runCatching { synced.write(written, state.value.googleBackup) }
        val cloud = writing?.getOrNull() == true
        // The item written without the recovery key: nothing left to take out of it (issue #20).
        if (cloud && written?.recoveryKey == null) sessions.ifNow(c) { vault.delete("recovery-item-due") }
        val missing = if (cloud || !state.value.googleBackup) null else synced.missing()
        sessions.ifNow(c) { mutable.update { it.copy(backedUp = cloud, backupMissingReason = missing) } }
        cloudOpens(c, ownCopyOpens(), settled, sure = read.isSuccess && writing?.isFailure != true)
    }

    /** Block Store gave no answer the last time either. */
    @Volatile private var unsureBefore = false

    /** For the red dot (`AppState.needsWayBack`). No "no" yet: in a vault that is not here (its passkeys and key are not
     *  known), before the hub was heard (the item waits for it), and the first time Block Store gives no answer (not
     *  [sure]; a phone without Google Play never does). Asked again in front (`active`). */
    private fun cloudOpens(c: YoClient, opens: Boolean, settled: Boolean, sure: Boolean) {
        val before = vault.has(PASSKEY_BEFORE) && c.hasVault() && !c.inVault()
        val known = opens || settled && (sure || unsureBefore) && (c.hasVault() || !c.inVault()) && !vault.has("vault-mode-due")
        if (settled) unsureBefore = !sure
        sessions.ifNow(c) { mutable.update { it.copy(passkeyBefore = before, cloudOpens = if (known) opens else it.cloudOpens) } }
    }

    /** After a registration by the account key: what may go in now, the rest once the vault's step is through. */
    private fun syncItemOnceHeard() {
        syncItem(settled = false)
        scope.launch(Dispatchers.IO) { syncItemAgain() }
    }

    /** Not backed up yet: in a vault its door first, which may still be to make. */
    private fun syncItemAgain() {
        client?.let {
            // Asked in the turn: a step under way (the start's) may just have made it.
            synchronized(vaultTurn) {
                val doorless = if (it.hasVault()) !ownDoor(it) else it.inVault()
                if (doorless || vault.has("vault-mode-due")) vaultStep(it)
            }
        }
        syncItem()
    }

    /** The person's "Back up to Google" choice: kept beside the account (`google-backup`), so it outlives a sign-out. */
    private fun backupWanted() = !BuildConfig.FLOSS && vault.read("google-backup") == null

    /** "Back up to Google": on only with end-to-end encryption (a screen lock); else it says why and stays off. */
    suspend fun googleBackup(on: Boolean) {
        changes.withLock {
            mutable.update { it.copy(googleBackup = on) }; persist()
            if (on) vault.delete("google-backup") else vault.write("google-backup", byteArrayOf(0))
        }
        if (on) syncItemAgain() else syncItem()
        if (on && !state.value.backedUp) error(context.getString(when (state.value.backupMissingReason) {
            CloudMissing.DEVICE_BACKUP -> R.string.google_backup_needs_device_backup
            CloudMissing.SCREEN_LOCK -> R.string.google_backup_needs_screen_lock
            null -> R.string.google_backup_not_yet
        }))
    }

    internal fun passkeyAccount(): Pair<String, ByteArray>? = client?.let { c ->
        c.username()?.let { it to c.userId().hexBytes() }
    }

    internal suspend fun keepPasskey(answer: Passkeys.Answer, replace: Boolean = false) = saveRecovery(answer, replace = replace)

    /** One step under what is kept (`Sessions.ifNow`), which waits for no request: a key made here is cleared with its
     *  account, or not made at all. Only in memory until its save begins (`saveRecovery`): it leaves its screen only once
     *  saved, so before that nobody can hold it. */
    fun prepareRecovery() {
        val made = newRecoveryKey()
        sessions.ifNow(client ?: return) {
            val held = state.value.hasVault
            // The vault's door has its key with the person alone (issue #20): one is made (`newVaultRecoveryKey`), never
            // shown again.
            if (held && state.value.secured) return@ifNow
            val code = state.value.recovery ?: (vault.read("recovery-pending") ?: vault.read("recovery"))?.decodeToString() ?: made
            mutable.update { it.copy(recovery = code) }
        }
    }

    /**
     * The key saved at the hub, before it leaves its screen; throws `RecoveryReplaces` where the person is asked first.
     * `askPasskey`: a backup only the passkey opens keeps that door in the new one, for which the passkey is asked. The
     * key's name for `markRecoverySaved`.
     */
    internal suspend fun keepRecovery(replace: Boolean, askPasskey: suspend () -> Passkeys.Answer): String? {
        val passkeyOnly = replace && state.value.run { secured && !hasVault } && !vault.has("recovery")
        val answer = if (passkeyOnly) askPasskey() else null
        try { saveRecovery(answer, replace = replace) } catch (e: YoException.Closed) {
            // The client closed under the app: through the one opened again.
            if (!reopenClosed()) throw e
            saveRecovery(answer, replace = replace)
        }
        return recoveryName()
    }

    /** Names the recovery key the hub has, without telling it: with the vault its door's id, else a hash. */
    private fun recoveryName(): String? = client?.takeIf { it.hasVault() }
        ?.let { c -> c.vaultDoors().firstOrNull { it.kind.toInt() == 1 }?.id?.sha256Hex() }
        ?: vault.read("recovery")?.sha256Hex()

    /** A recovery key made here that the hub does not have yet and someone may hold: an app before this one shared it
     *  unsaved. */
    internal fun unsavedRecovery(): Boolean =
        vault.has("recovery-pending") && !vault.has("recovery") && !vault.has("recovery-pending-unseen")

    /** Kept until the hub answered. One not kept before is noted as unseen: it leaves its screen only once saved. */
    private fun stageRecovery(code: String) {
        if (vault.read("recovery-pending")?.decodeToString() != code) vault.write("recovery-pending-unseen", byteArrayOf(1))
        vault.write("recovery-pending", code.toByteArray())
    }

    /** Only while it is surely still this key: one not readable throws and stays. */
    private fun unstageRecovery(code: String) {
        if (vault.read("recovery-pending")?.decodeToString() == code) vault.delete("recovery-pending")
    }

    /** Whether the hub's backup under this key is this very account's: its save's answer was lost. */
    private fun backedUp(c: YoClient, code: String): Boolean {
        val sealed = openBackup(transport, null, YoDoor.RecoveryKey(code))?.sealed ?: return false
        return runCatching {
            val account = JSONObject(sealed.decodeToString()).getJSONObject("account")
            decode(account.getString("userID")).contentEquals(c.userId().hexBytes()) &&
                decode(account.getString("accountKey")).contentEquals(c.accountSecret())
        }.getOrDefault(false)
    }

    /** The person has this key (`keepRecovery`'s name): it was on the screen, or went into a file or an app. Only the
     *  one the hub has counts. */
    suspend fun markRecoverySaved(name: String?) {
        if (name == null || recoveryName() != name) return
        mutable.update { it.copy(recoverySaved = true) }; changes.withLock { persist() }
        // The vault notes the recovery key's door as confirmed (Oy spec 2.6).
        // Not there now (offline): with the next `vaultStep`.
        client?.takeIf { it.hasVault() }?.let { c ->
            runCatching {
                c.vaultDoors().firstOrNull { it.kind.toInt() == 1 }?.let { door -> sessions.ifNow(c) { vault.write(KEY_CONFIRMING, door.id) } }
                confirmSavedKey(c)
            }
            showVault(c)
        }
    }

    /**
     * "Turn Off Recovery Key" (iOS `newRecoveryKey`): the backup is made at once under a new key and a new K (the core
     * makes it, spec 2.4), so the saved key, with any copy of the record it opened, stops working now; the new one shows
     * "Not Saved" until it is saved. A passkey door is made anew too: `askPasskey` (the system's sheet) gives its PRF;
     * cancelled, nothing changes. The new key is staged first (`recovery-pending`): if the hub's answer is lost, the
     * next try opens the backup with it.
     */
    internal suspend fun turnOffRecovery(show: Boolean = true, askPasskey: suspend () -> Passkeys.Answer) =
        accountTurn.withLock {
        val c = client ?: return@withLock
        if (c.hasVault()) {
            // The vault draws a new key and re-seals every surviving passkey door without asking any passkey again. The
            // key is shown once (in memory until then) and kept nowhere (issue #20).
            // Turned off (`show` false): the new key is shown to nobody, so the one saved before opens nothing and no
            // one holds the new one.
            val made = c.newVaultRecoveryKey()
            val code = made.takeIf { show }
            doorKey = code
            check(c === client)
            vault.delete("recovery"); vault.delete("recovery-pending")
            val hasPasskey = c.vaultDoors().any { it.kind.toInt() == 2 }
            passkeyBackup = hasPasskey
            mutable.update { it.copy(secured = true, recovery = code, recoverySaved = false).showing(true, c.vaultDoors()) }
            changes.withLock { persist() }
            syncItem()
            return@withLock
        }
        if (RecoveryRules.waitsForVault(c.inVault(), state.value.secured, vault.has("recovery"))) error(context.getString(R.string.recovery_save_failed))
        val (backup, _) = listOfNotNull(vault.read("recovery"), vault.read("recovery-pending")).map { it.decodeToString() }
            .firstNotNullOfOrNull { key -> openBackup(transport, null, YoDoor.RecoveryKey(key))?.let { it to key } }
            ?: error(context.getString(R.string.ui_recovery_key_missing))
        check(c === client)
        val door = if (backup.record.byPasskey.isEmpty()) YoPasskeyDoor.None else {
            val answer = try { askPasskey() } catch (_: androidx.credentials.exceptions.GetCredentialCancellationException) {
                return@withLock
            }
            check(answer.user.contentEquals(c.userId().hexBytes())) { context.getString(R.string.no_passkey) }
            YoPasskeyDoor.New(answer.prf)
        }
        check(c === client)
        val code = newRecoveryKey()
        stageRecovery(code)
        val sealed = JSONObject(backup.sealed.decodeToString()).put("code", code)
        sealed.optJSONObject("account")?.put("byCode", true)?.put("codeAuth", true)
        c.putBackup(sealed.toString().toByteArray(), code, door)
        check(c === client)
        vault.write("recovery", code.toByteArray()); vault.delete("recovery-pending")
        val passkey = door is YoPasskeyDoor.New
        mutable.update { it.copy(recovery = code, recoverySaved = false, recoveryPasskey = passkey) }; changes.withLock { persist() }
        syncItem()
    }
    /** The recovery key this phone saved, to show it again; with the vault none is saved, only the one this process
     *  just set as its door (issue #20). */
    internal fun savedRecovery(): String? =
        if (client?.hasVault() == true) doorKey else vault.read("recovery")?.decodeToString()

    /** With the vault: the key whose door this process set, shown once (issue #20); in memory only. */
    private var doorKey: String? = null

    /** The key's screen closed: with the vault the key it showed is forgotten here too (issue #20, shown once). */
    fun forgetShownRecovery() {
        // Off the main thread: the core may be busy with a request.
        scope.launch(Dispatchers.IO) {
            accountTurn.withLock {
                if (runCatching { client?.hasVault() }.getOrNull() != true) return@withLock
                doorKey = null
                mutable.update { it.copy(recovery = null) }
            }
        }
    }

    internal suspend fun hasRecoveryPasskey(): Boolean = accountTurn.withLock {
        val c = client
        if (c?.hasVault() == true) return@withLock c.vaultDoors().any { it.kind.toInt() == 2 }
        val code = vault.read("recovery")?.decodeToString() ?: return@withLock state.value.recoveryPasskey
        val record = openBackup(transport, null, YoDoor.RecoveryKey(code))?.record ?: return@withLock false
        record.byPasskey.isNotEmpty() && record.authPasskey.isNotEmpty()
    }

    internal suspend fun removeRecoveryPasskey() = saveRecovery(null, removePasskey = true)

    /** `replace`: the person said so. `rescue`: at the start, only for the client it began with. */
    private suspend fun saveRecovery(answer: Passkeys.Answer?, removePasskey: Boolean = false, replace: Boolean = false,
        rescue: YoClient? = null) = accountTurn.withLock {
        val c = client ?: error(context.getString(R.string.recovery_save_failed))
        if (rescue != null && (c !== rescue || state.value.secured || !vault.has("recovery-pending") || vault.has("recovery"))) return@withLock
        val mayBeHeld = unsavedRecovery()
        if (rescue != null && !mayBeHeld && c.hasVault()) return@withLock
        if (answer != null) check(answer.user.contentEquals(c.userId().hexBytes()))
        val old = vault.read("recovery")?.decodeToString()
        // At the start only what is kept counts. Not readable (the Keystore): that throws, and nothing happens.
        val shown = state.value.recovery.takeIf { rescue == null } ?: vault.read("recovery-pending")?.decodeToString()
        if (c.hasVault()) {
            // Vault accounts write doors directly; passkey doors belong to PasskeysPage (only keep a new PRF if ever given).
            if (answer != null) c.addPasskeyDoor(answer.prf, byteArrayOf(), "")
            else if (!removePasskey) saveRecoveryDoor(c, shown ?: error(context.getString(R.string.ui_recovery_key_missing)), replace, rescue != null)
            syncVaultPasskeyState(c)
            syncItem()
            return@withLock
        }
        if (RecoveryRules.waitsForVault(c.inVault(), state.value.secured, old != null)) error(context.getString(R.string.recovery_save_failed))
        val code = if (removePasskey) checkNotNull(old) else shown ?: if (answer != null) newRecoveryKey()
            else error(context.getString(R.string.ui_recovery_key_missing))
        if (answer == null && !removePasskey && state.value.secured) {
            if (old == code) return@withLock
            // Without `old` only the passkey opens the backup there: asked below, then replaced with the passkey's answer.
            check(old == null && !replace) { context.getString(R.string.recovery_save_failed) }
        }
        val backup = old?.let { openBackup(transport, null, YoDoor.RecoveryKey(it)) }
        if (removePasskey) checkNotNull(backup)
        // Its own backup is written again; else nothing is replaced unasked, and a first one goes only as one.
        val first = !replace && (backup == null || code != old)
        val there = first && backedUp(c, code)
        if (rescue != null && !RecoveryRules.rescued(mayBeHeld, there)) {
            sessions.ifNow(c) { unstageRecovery(code) }
            return@withLock
        }
        if (first && !there) RecoveryRules.question(c.hasBackup())?.let { throw it }
        // The passkey's door kept only under the same recovery key (the same K); any other door change a new K (the core's).
        val passkey = if (removePasskey) YoPasskeyDoor.None else answer?.let { YoPasskeyDoor.New(it.prf) }
            ?: backup?.takeIf { code == old }?.let { YoPasskeyDoor.Keep(it.record) } ?: YoPasskeyDoor.None
        val kept = (passkey as? YoPasskeyDoor.Keep)?.record
        val byPasskey = answer != null || kept?.byPasskey?.isNotEmpty() == true
        val passkeyAuth = answer != null || kept?.authPasskey?.isNotEmpty() == true
        val account = JSONObject().put("username", c.username()).put("userID", encode(c.userId().hexBytes()))
            .put("accountKey", encode(c.accountSecret())).put("byPasskey", byPasskey).put("byCode", true)
            .put("codeAuth", true).put("passkeyAuth", passkeyAuth).put("backupVersion", 3)
        val sealed = JSONObject().put("account", account).put("code", code).toString().toByteArray()
        val before = vault.has("recovery-pending")
        checkNotNull(sessions.ifNow(c) {
            if (code != old && RecoveryRules.staged(answer != null, state.value.secured)) stageRecovery(code)
        })
        try {
            if (first && !there) c.putFirstBackup(sealed, code, passkey)
            else if (!there || answer != null) c.putBackup(sealed, code, passkey)
        } catch (e: YoException.Refused) {
            val status = e.status.toInt()
            if (!before && RecoveryRules.surelyNotThere(status)) sessions.ifNow(c) { unstageRecovery(code) }
            throw (if (first && !there) RecoveryRules.refused(status) else null) ?: e
        }
        checkNotNull(sessions.ifNow(c) {
            vault.write("recovery", code.toByteArray()); vault.delete("recovery-pending")
            passkeyBackup = byPasskey
            mutable.update { it.copy(secured = true, recovery = code, recoveryPasskey = passkeyAuth && byPasskey,
                recoverySaved = code == old && it.recoverySaved) }
        })
        changes.withLock { persist() }
        syncItem()
    }

    /** The recovery key's door in the vault, in `saveRecovery`'s turn: the vault read anew just before, and another key's
     *  door there replaced only if the person said so. */
    private suspend fun saveRecoveryDoor(c: YoClient, code: String, replace: Boolean, rescue: Boolean) {
        // `doorKey`: made or saved by this process already, so it shows without the hub.
        val current = doorKey == code || run { c.vaultSync(); c.recoveryKeyDoorCurrent(code) }
        if (!current) {
            if (!replace && c.vaultDoors().any { it.kind.toInt() == 1 }) throw RecoveryReplaces(sure = true)
            if (rescue && c.ownDevices().size != 1) return
            check(c === client)
            c.setRecoveryKeyDoor(code)
        }
        // Kept nowhere with the vault (issue #20): after the start's rescue only on a screen open now.
        checkNotNull(sessions.ifNow(c) {
            doorKey = code.takeIf { !rescue || state.value.recovery == code }
            vault.delete("recovery"); vault.delete("recovery-pending")
            mutable.update { it.copy(secured = true, recovery = doorKey, recoverySaved = current && it.recoverySaved) }
        })
    }
    /** While Yo is in front, Wi-Fi stays out of power save: an idle phone's radio otherwise sleeps between beacons
     *  and a Yo's packets wait at the access point (measured up to 400 ms on the A34). Android ends it by itself
     *  when the screen goes off or Yo leaves the foreground. */
    private val lowLatency = runCatching {
        context.getSystemService(android.net.wifi.WifiManager::class.java)
            .createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "yo:foreground")
            .apply { setReferenceCounted(false) }
    }.getOrNull()
    private val unsentNote = UnsentNote(vault)
    private val replacedNote = ReplacedNote(vault)
    /** The start screen shows it, and is in front. */
    fun replacedSeen() { scope.launch(Dispatchers.IO) { if (client == null) replacedNote.over() } }
    /** The Yos, photos and videos from here the hub has not taken, whether they go by themselves or ask for a tap; not what waits
     *  for its receiver. Null: signed out. */
    private suspend fun unsent(): UnsentNote.Waiting? {
        val c = client ?: return null
        val ids = media.unsentIds() + unsentYos.numbers().filterKeys { friendOf(it) != null }.values.flatten()
        val goes = c.outboxGoes(); val core = c.waitingUnheld() > 0u
        return UnsentNote.Waiting(ids, core, unsure = goes && !core)
    }
    /** 15 minutes after Yo was left, only a look here, with or without a network: one notification for all that is unsent. */
    suspend fun noteUnsent() {
        val began = sessions.now ?: return
        // Yo may just have started for it: what can go now goes first, and an upload on its way is no Yo to be opened for.
        for (second in 0 until 360) {
            if (foreground || unsent()?.none != false && !sends.goesOn()) return
            if (second >= 20 && !media.uploads && unsent()?.unsure == false) break
            kotlinx.coroutines.delay(1_000)
        }
        val waiting = unsent() ?: return
        if (waiting.none || media.uploads) return
        sessions.during(began.id) {
            if (!foreground && notifications.mayNoteUnsent() && unsentNote.tell(waiting)) notifications.unsent(true)
        }
        if (foreground) notifications.unsent(false)
        settleUnsent()
    }
    private var settling: Job? = null
    /** The notification goes with the last one that was sent or taken back, also where the app that showed it is gone; and
     *  what went is forgotten, or the next one would count as told of already. Looks until that is known and nothing is shown. */
    @Synchronized private fun settleUnsent(): Job = settling?.takeIf { it.isActive } ?: scope.launch(Dispatchers.IO) {
        while (true) {
            val now = unsent() ?: return@launch
            unsentNote.look(now)
            if (now.none) return@launch notifications.unsent(false)
            if (!now.unsure && !notifications.notesUnsent()) return@launch
            kotlinx.coroutines.delay(if (now.unsure) 500 else 5_000)
        }
    }.also { settling = it }
    /** Android soon takes the network from an app nobody sees, and halts it: a photo on its way, or a Yo that waited for a
     *  network, stayed until Yo was opened again. A worker keeps both for up to ten minutes at a time. As something
     *  else comes before Yo: swiped out of the recent apps it has no time for it later; and as it stopped, for what came between. */
    private fun left() {
        if (client != null) command {
            val goes = goesOn()
            if (goes && !onTop) YoWork.enqueue(context, "left")
            // Also for one still on its way: it is looked at then. Once for each time Yo is left: planned anew as it stops, a Yo
            // that ends right then had none.
            if (!notePlanned && (goes || unsent()?.none == false) && !onTop) { notePlanned = true; YoWork.enqueueUnsent(context) }
        }
    }
    @Volatile private var notePlanned = false
    private suspend fun goesOn() = media.goesOn() || sends.goesOn()
    /** The worker's, after Yo was left (it runs with a network): what is on its way or waits goes. False: something is still
     *  to be tried again. */
    suspend fun finishSends(): Boolean {
        repeater.now()
        try { remake() } catch (e: CancellationException) { throw e } catch (e: Exception) { failed(e, sessions.origin) }
        media.settled()
        kotlinx.coroutines.withTimeoutOrNull(60_000) { while (sends.goesOn()) kotlinx.coroutines.delay(500) }
        // Before Android halts Yo again: a look of the one that runs comes every 5 s.
        kotlinx.coroutines.withTimeoutOrNull(6_000) { settleUnsent().join() }
        return !goesOn()
    }
    fun active(on: Boolean) {
        stuck.active(on)
        foreground = on; Push.opened = on
        runCatching { if (on) lowLatency?.acquire() else lowLatency?.release() }
        if (on) {
            connection.hub.foreground(); connection.show()
            notifications.unsent(false); YoWork.cancelUnsent(context)
            // The hub's connections may be gone (the phone slept, the network moved on).
            transport.foreground(true, welcome = client == null && !state.value.loading) { online.trySend(Unit) }
            client?.let { c -> scope.launch(Dispatchers.IO) { removed.open(c.userId()) } }
            online.trySend(Unit) // a wait grown in the background (the connection kept) ends here
        } else {
            transport.foreground(false)
            left()
        }
        if (on) { preloadSound(); refreshSupport() }
        else if (state.value.refusedLater) mutable.update { it.copy(refusedLater = false) }
        if (on && client != null) command { media.connected() }
        if (on) settleUnsent()
        present { foreground(it, on) }
        if (on && state.value.updating && !state.value.loading) keepResuming()
        else if (on) command {
            listen()
            client?.let { source ->
                Push.register(context)
                if (featuresDue()) scope.launch(Dispatchers.IO) { vaultHeard(source, force = true) }
                unasked {
                    // In parts: `listen` above goes on with a long inbox.
                    absorb(source.maintenancePart(), source)
                    if (source === client) clearSeen(source)
                }
            }
            media.wake(); repeater.now()
            command { remake() }
            // Back from Android Settings with a screen lock or Google's backup turned on or off: the cloud copy follows at once.
            if (state.value.run { backupMissing || cloudOpens == null || googleBackup && synced.missing() != null }) syncItemAgain()
        } else {
            listen()
            // A Yo that waits here was the listener's to show; nothing else wakes Yo for it now.
            scope.launch(Dispatchers.IO) { wakeForDeferred() }
        }
    }

    /** A Yo taken from the hub waits for its sender's new device to be looked up: the inbox pass again when it is due. */
    private fun wakeForDeferred(parked: Long? = null) {
        (parked ?: client?.deferredDueMs()?.toLong())?.let { YoWork.enqueueDeferred(context, it) }
    }

    internal fun keepConnection(on: Boolean) {
        mutable.update { it.copy(keepConnection = on) }
        listen()
    }

    private val refusalsKept by lazy { context.getSharedPreferences("hub-refusals", Context.MODE_PRIVATE) }
    /** The hub answered this device's own request: whatever it refused before is over. */
    private fun hubTook() {
        if (refusalsKept.contains("now")) refusalsKept.edit { remove("now") }
        if (state.value.refused) mutable.update { it.copy(refused = false, refusedLater = false) }
    }
    /** The inbox failed with [e]: a 401 left after the core signed anew counts, anything else says nothing. */
    private suspend fun hubRefused(e: Exception, c: YoClient) {
        if (e !is YoException.Refused || e.status.toInt() != 401 || c !== client) return
        val user = c.userId(); val time = System.currentTimeMillis()
        val now = (HubRefusals.of(refusalsKept.getString("now", null))?.takeIf { it.user == user } ?: HubRefusals(user)).refused(time)
        refusalsKept.edit { putString("now", now.text()) }
        if (state.value.refused || !now.lasts(time)) return
        val answers = try { transport.publicGet("/.well-known/yo-hub", 8).first == 200 }
            catch (e: CancellationException) { throw e } catch (_: Exception) { false }
        if (!answers) return
        sessions.ifNow(c) { mutable.update { it.copy(refused = true) } }
    }
    fun refusedNotNow() = mutable.update { it.copy(refusedLater = true) }

    @Synchronized private fun listen() {
        if (!(foreground || state.value.keepConnection)) {
            listening?.cancel()
            listening = null
            return
        }
        if (listening?.isActive == true || client == null || state.value.update) return
        listening = scope.launch(Dispatchers.IO) {
            val waits = InboxWaits()
            var failed = false
            while (isActive && (foreground || state.value.keepConnection) && !state.value.update) {
                val began = sessions.now ?: break
                val c = began.client
                try {
                    syncing.withLock {
                        absorb(c.savedEvents(), c)
                        Lat.mark("sync.wait")
                        val more = c.inboxMore()
                        // Shown first, saved right after (`saveReceived`); unsaved, nothing is acknowledged at the hub.
                        // In front a long inbox shows part by part; behind, one notification for all of it.
                        val wait = connection.hub.inboxWait(failed)
                        val events = try { if (inFront) c.syncPartUnsaved(wait) else c.syncUnsaved(wait) } catch (e: Exception) { failed = parkedWait(e, c::deferredDueMs) == null; throw e }
                        failed = false; catchingUp = more
                        if (c === client) hubTook()
                        ownDevice.markFetched(c.userId(), c.deviceKey())
                        Lat.mark("sync.got ${events.size}")
                        val wake = if (events.isNotEmpty() && state.value.keepConnection && !inFront)
                            context.getSystemService(android.os.PowerManager::class.java)
                                .newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "yo:inbox")
                                .apply { setReferenceCounted(false); acquire(5_000L) }
                        else null
                        try {
                            try { if (c === client) { absorb(events, c) { c.saveReceived() }; clearSeen(c) } }
                            finally { c.saveReceived() } // for an absorb that stopped early; a no-op after one
                            if (events.isNotEmpty()) StorageFull.written()
                        } finally { if (wake?.isHeld == true) wake.release() }
                        Lat.mark("sync.absorbed")
                        tellOfMissing(c)
                        // absorb refreshed the list for events; an empty answer may still have changed the core's lists
                        if (events.isEmpty()) refresh()
                    }
                    mutable.update { it.copy(lastSync = android.os.SystemClock.elapsedRealtime()) }
                    if (c.waitingUnheld() == 0u) Problems.resolve(ProductProblem.WAITING)
                    // The hub answers again though no other network came: what waited for it goes.
                    if (waits.answered()) { media.connected(sure = false); repeater.now() } else media.wake()
                } catch (e: CancellationException) { throw e }
                catch (e: YoException.Replaced) { withContext(NonCancellable) { signOut(replaced = true, only = began.id) }; break }
                catch (e: YoException.Closed) { if (!reopenClosed()) withTimeoutOrNull(waits.next(foreground, network = !connection.hub.local)) { online.receive() } }
                catch (e: Exception) {
                    StorageFull.failed(e) // a Yo not saved stays at the hub: said, and fetched again
                    hubRefused(e, c)
                    val limited = e is YoException.Refused && e.status.toInt() == 429
                    val parked = parkedWait(e, c::deferredDueMs)
                    withTimeoutOrNull(waits.next(foreground, limited, !connection.hub.local, parked)) { online.receive() }
                }
            }
        }
    }
    /** Yos of a long inbox that came after its first part (`syncPartUnsaved`): shown, no sound or tick for each. */
    @Volatile private var catchingUp = false
    private var registeredPush: Pair<Long, String>? = null
    /** The session whose push token the hub has: Status says Ready for it, No Token otherwise (as iOS). */
    val pushSession = MutableStateFlow<Long?>(null)
    /** F-Droid: the hub does not take the push app's address (`pushRefused`); the kept connection wakes Yo. */
    val pushRefused = MutableStateFlow(false)

    /** Whether the hub has `token` for this session (false: signed out meanwhile). */
    private suspend fun registerPush(token: String, again: Boolean): Boolean = accountTurn.withLock {
        val c = client ?: return@withLock false
        val registration = sessionId to token
        if (again || registeredPush != registration) {
            try { c.setPush(Push.PLATFORM, token) } catch (e: YoException) {
                if (!pushRefused(e)) throw e
                // Not an error to try again: said in Status, and the connection stays.
                pushRefused.value = true; registeredPush = null; pushSession.value = null
                return@withLock false
            }
            registeredPush = registration
        }
        pushRefused.value = false
        pushSession.value = registration.first
        true
    }

    private suspend fun clearPush() = accountTurn.withLock {
        val c = client ?: return@withLock
        c.setPush(0u, "")
        registeredPush = null
        pushSession.value = null
        pushRefused.value = false
    }

    /** Every way of the token to the hub, one at a time. */
    internal val push = PushRegistration(
        token = { renew -> Push.token(context, renew) },
        register = { token, again ->
            try { registerPush(token, again) } catch (e: YoException.Closed) { if (reopenClosed()) registerPush(token, again) else throw e }
        },
        none = { if (BuildConfig.FLOSS) clearPush() },
        unsure = {
            accountTurn.withLock { registeredPush = null; pushSession.value = null }
            Push.register(context) // the work tries again until the hub has the token there is
        }, over = sessions::isOver)

    /** Settings › Status, and the banner's retry: nothing while one runs. */
    fun renewPush() {
        val began = sessions.now ?: return
        if (!push.begin(began.id)) return
        command(began.id) {
            try { push.renew(began.id) } catch (e: CancellationException) { throw e } catch (e: YoException.Replaced) { throw e }
            catch (e: YoException.Closed) { throw e }
            catch (e: Exception) { sessions.during(began.id) { Problems.report(e) { renewPush() } } }
        }
    }

    suspend fun syncPush() {
        client?.hurry()
        // The listener fetches for Yo in front. Leaving, it is stopped before it may have taken in what it fetched
        // (kept by the core, `savedEvents`): this pass takes it in.
        if (inFront && listening?.isActive == true) return
        // Woken by a push: a pooled connection may have died while the process was frozen or the phone slept, and a
        // request on it fails only after the ping times out; the push then ends in the fallback. A fresh one instead.
        transport.forgetConnections(now = true)
        var parked: Long? = null
        syncing.withLock {
            // Woken though signed out: the hub not told yet; asked now (online, a push came).
            val c = client ?: return run { if (pushOff.pending) runCatching { pushOff.retry(transport) } }
            absorb(c.savedEvents(), c)
            // Only new senders the hub does not name yet: nothing failed, no "you may have received a Yo".
            try { absorb(c.sync(0u), c) } catch (e: Exception) { parked = parkedWait(e, c::deferredDueMs) ?: throw e }
            ownDevice.markFetched(c.userId(), c.deviceKey())
            if (c === client) clearSeen(c)
            if (c === client) {
                mutable.update { it.copy(lastSync = android.os.SystemClock.elapsedRealtime()) }
            }
        }
        // A friend's Yo may be behind theirs: again when it is worth it.
        parked?.let { return wakeForDeferred(it) }
        // As Signal's "you may have new messages": gone once the inbox came through.
        notifications.clear(listOf(FALLBACK))
        wakeForDeferred()
        // What the pass leaves (the hub's ack, receipts) goes now, after the notification: left for the next push, the
        // next Yo's fetch waited for it (an ack and a receipt, ~350 ms on the A34).
        try {
            syncing.withLock {
                val c = client ?: return@withLock
                absorb(c.sync(0u), c)
                ownDevice.markFetched(c.userId(), c.deviceKey())
                if (c === client) clearSeen(c)
            }
        } catch (e: CancellationException) { throw e } catch (_: Exception) { /* The next pass sends it. */ }
        // Keep the process eligible to complete downloads started by the inbox pass.
        withTimeoutOrNull(15_000) {
            state.first { snapshot -> snapshot.media.none { !it.ready } }
        }
    }

    /** [code]: why the inbox pass after the push failed (`YoWork.fallbackCode`), counted for the admin page. [began]: the
     *  session it ran in; with that over (its client closed by the sign-out), nothing. */
    suspend fun pushFallback(code: String, began: Session<YoClient>? = null) = changes.withLock {
        if (!inFront && (began == null || sessions.isNow(began))) {
            crashes.countNotificationFallback(code)
            notifications.show(listOf(YoNews(FALLBACK, "$FALLBACK:${java.util.UUID.randomUUID()}", ListKind.YO)), began?.id)
        }
    }

    /** [tap]: the work's id, by which the widget knows its own Yo's end (null: nothing to say), and the Yo's number in the
     *  core: Android runs a work it stopped, or Yo ended in, once more from its start, and that sends no second one.
     *  [unknown]: [YoWork.mayHaveGone]. */
    suspend fun sendWidgetYo(tap: java.util.UUID, key: String?, account: String?, latest: Boolean, unknown: Boolean) {
        var said: String? = null
        try { said = sendWidgetYo(key, account, latest, tap.toString(), unknown) } finally { widgetEnds.tryEmit(tap to said) }
    }
    suspend fun sendWidgetYo(key: String?, account: String?, latest: Boolean, tap: String? = null, unknown: Boolean = false): String? {
        val began = sessions.now ?: return null
        if (!latest && account != began.client.userId()) return null
        // It is kept already, for the bar's tap or to go by itself; or it went from there.
        if (tap != null) unsentYos.of(tap)?.let { return unsentSays(it) }
        // Who was the latest then is not known either.
        if (unknown && latest) return null
        val snapshot = state.value
        val friend = if (latest) snapshot.widgetSender() else snapshot.friends.firstOrNull {
            it.key == key && productWidgetEligible(it.blocked, it.request, it.gone)
        }
        friend ?: return null
        // Gone, as far as the core still knows; else the bar's tap decides, never a second Yo by itself.
        if (unknown) {
            val c = clientOf(began.id) ?: return null
            val went = tap != null && undelivered.of(c)?.hasTap(tap, c) == true
            if (sessions.during(began.id) { unsentYos.addUnlessGone(friend.target, tap) { went } } != true) return null
            markUnsent(friend.target)
            return copy(ProductText.NOT_SENT)
        }
        return sends.send(friend, began, tap)
    }
    /** How the last widget Yos ended, by their taps: the widget says it, also where the end came before it asked. */
    internal val widgetEnds = kotlinx.coroutines.flow.MutableSharedFlow<Pair<java.util.UUID, String?>>(replay = 16,
        onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST)

    /** A notification's "Mark as read" or "Yo Back" dealt with `thread` here: tell this account's other devices. */
    suspend fun markSeenFromNotification(thread: String, account: String?) = withContext(Dispatchers.IO) {
        val c = client ?: return@withContext
        if (c.userId() != account) return@withContext
        // Saved before the work ends, and the process with it. Always: a try before may have been cut off.
        unseen.seen(thread); saveList(c)
        c.markSeen(listOf(thread.removePrefix("group:")))
    }

    fun widgetAccount() = client?.userId()

    /** A name typed in: added at the bottom once the hub said who it is, then sent a Yo (the first goes as a request,
     *  as "Add & Yo"): "Sent Yo" where the bar stands, then it rises (`yo_ui::list`). YoGPT at sign-up: no Yo. */
    suspend fun add(typed: String, yo: Boolean = true, mark: String? = null) {
        val c = client ?: return
        val name = usernameCanonical(typed)
        require(name.isNotBlank()) { context.getString(R.string.type_name) }
        if (usernameSkeleton(name) == usernameSkeleton(state.value.username ?: "")) error(copy(ProductText.THATS_YOU))
        // Never added unchecked: without the hub's answer the name could be nobody's.
        // No answer: the banner says why (`Problems`), the name stays in the field for another try.
        val found = c.whois(name) ?: error(copy(ProductText.NO_SUCH_USER))
        if (c !== client) return
        if (mark != null && !uniffi.yo.codeMatches(found.user, found.accountKey, mark)) error(uniffi.yo.productCodeMismatch(found.username ?: name, Words))
        val known = known(found.username ?: name, found.user)
        if (known != null && mark != null) matched(c, known.user, found.accountKey)
        if (known != null) { showSent(known, copy(ProductText.ALREADY_ADDED)); return }
        addFriend(c, found.username ?: name, found.user, found.bot, yo)
        if (mark != null) matched(c, found.user, found.accountKey)
    }
    /** Their code named the key the hub names: noted for a friend on the list, on all of this account's devices. */
    private suspend fun matched(c: YoClient, user: String?, key: ByteArray) {
        if (user == null) return
        try { c.matchCode(user, key) } catch (e: CancellationException) { throw e } catch (e: YoException.Replaced) { throw e }
        catch (_: Exception) { /* Not noted: they are a friend as without a code. */ }
    }
    /** What the own code says of this account's key; none without an account open. */
    suspend fun codeMark(): String? = withContext(Dispatchers.IO) { runCatching { client?.codeMark() }.getOrNull() }
    private fun known(spelled: String, user: String?) = state.value.friends.firstOrNull { it.group == null && !it.gone &&
        ((user != null && it.user == user) || usernameSkeleton(it.name) == usernameSkeleton(spelled)) }
    /** [yo]: their first Yo goes on its own, the field free meanwhile; a failure says so on the bar, as any tap's. */
    private suspend fun addFriend(c: YoClient, spelled: String, user: String?, bot: Boolean = false, yo: Boolean) {
        var number: String? = null
        friendAdded(
            kept = { changes.withLock {
                known(spelled, user)?.let { return@withLock it }
                user?.let { removedUsers.remove(it) }
                // The lookup said whether it is a bot: "/" at once, not first with the next refresh.
                val friend = Friend(name = spelled, color = nextColor(state.value.friends), user = user, bot = bot)
                // Before the friend: with them on the list and Yo ended here, nobody would send it.
                if (yo) number = sessions.now?.takeIf { it.client === c }?.let { sends.hold(friend, it) }
                try { if (friend.user != null) c.setFriend(friend.user, friend.name, friend.color.toUByte()) }
                catch (e: Exception) { number?.let { unsentYos.done(friend.target, it) }; throw e } // not added: no Yo waits for it
                mutable.update { it.copy(friends = it.friends + friend) }; listFriends(); persist()
                friend
            } },
            yo = { friend -> if (yo) command { send(friend, number) } },
            stored = { store(c) },
        )
    }
    /**
     * Once per install: the invite Google Play kept for it (installed from justyo.co/NAME's Play link) becomes the
     * pending invite, offered after sign-up as an opened link is. Asked again only after a passing failure.
     */
    private fun readInstallReferrer() =
        InstallReferrerOnce({ vault.read(REFERRER_READ) != null }, { vault.write(REFERRER_READ, byteArrayOf(1)) })
            .run({ done -> InstallReferrer.read(context, done) }, ::usernameValid) { name -> command { invite(name) } }

    suspend fun invite(name: String) {
        mutable.update { it.copy(pendingInvite = name) }; changes.withLock { persist() }; consumeInvite()
    }
    /** An invite link's or scanned code's name: asked of the hub, then a dialog asks to add it and send a Yo (only a
     *  Yo, for one already on the list). Never added unverified: while the hub does not answer it stays pending for the
     *  next start or connection. A name not on Yo says so once and never comes back (where it failed the start:
     *  "Can't Open Your Account"). */
    private suspend fun consumeInvite() {
        val c = client ?: return
        val invited = state.value.pendingInvite ?: return
        val name = invitedName(invited)
        val mark = invitedMark(invited)
        val taken = suspend { mutable.update { it.copy(pendingInvite = null) }; changes.withLock { persist() } }
        // What is wrong with it is said in the invite's dialog, with only OK (as iOS).
        fun problem(text: String) = mutable.update { it.copy(invitation = Invitation(name.uppercase(), null, false, text)) }
        if (usernameSkeleton(name) == usernameSkeleton(state.value.username ?: "")) { taken(); problem(copy(ProductText.THATS_YOU)); return }
        val found = try { c.whois(name) } catch (e: CancellationException) { throw e } catch (e: Exception) {
            if (e is YoException.Replaced) throw e
            if (c !== client) return
            // No answer: asked again later, and the banner says why the link did nothing yet.
            if (e is YoException.Network || e is YoException.Refused) { sessions.ifNow(c) { Problems.report(e) { command { consumeInvite() } } }; return }
            taken(); mutable.update { it.copy(error = friendlyError(context, e)) }; return
        }
        if (c !== client || state.value.pendingInvite != invited) return
        taken()
        if (found == null) { problem(copy(ProductText.NO_SUCH_USER)); return }
        val key = mark?.let { found.accountKey }
        if (mark != null && !uniffi.yo.codeMatches(found.user, found.accountKey, mark)) { problem(uniffi.yo.productCodeMismatch(found.username ?: name, Words)); return }
        val spelled = found.username ?: name
        val known = known(spelled, found.user)
        // On the list already: the code says it now, whatever the dialog's answer.
        if (known != null && key != null) matched(c, known.user, key)
        mutable.update { it.copy(invitation = Invitation(known?.name ?: spelled, found.user, known != null, key = key)) }
    }
    /** "Add & Yo" (or "Yo"): the friend added as `add` puts it, then one Yo as a tap on its bar sends (and lifts it). */
    suspend fun acceptInvite(invitation: Invitation) {
        mutable.update { it.copy(invitation = null) }
        val c = client ?: return
        if (invitation.known) { known(invitation.name, invitation.user)?.let { send(it) }; return }
        addFriend(c, invitation.name, invitation.user, yo = true)
        invitation.key?.let { matched(c, invitation.user, it) }
    }
    fun askToConnect(request: ConnectRequest?) { mutable.update { it.copy(connecting = request) } }
    /** The connect link opened last, while its service is looked up: an older lookup's answer counts no more. */
    @Volatile private var opening: ConnectRequest? = null
    /** A connect link: once the account is loaded, the hub is asked first whether its service is on Yo. None there is
     *  "Not on Yo" at once, no question; a hub that does not answer asks as before. */
    suspend fun openConnect(request: ConnectRequest) {
        opening = request
        state.first { !it.loading }
        val onYo = client?.serviceOnYo(request.service) ?: true
        synchronized(this) {
            if (opening != request) return
            opening = null
        }
        if (onYo) askToConnect(request) else Problems.report(ProductProblem.NOT_ON_YO)
    }
    /** Allowed: that service's account is told the code, end-to-end encrypted. */
    suspend fun connect(request: ConnectRequest) {
        askToConnect(null)
        val c = client ?: return
        c.connectService(request.service, request.code)
        refreshLocal() // on the list at once, and kept with its name
    }
    fun dismissInvite() { mutable.update { it.copy(invitation = null) } }
    /** [number]: on disk already (`YoSends.hold`). */
    suspend fun send(friend: Friend, number: String? = null) {
        val began = sessions.now ?: return
        if (friend.gone) { showSent(friend, copy(ProductText.NOT_ON_YO)); return }
        click()
        scope.launch(Dispatchers.IO) { doneBy(friend.target) }
        if (friend.undo) { media.holdYo(friend); return }
        sends.send(friend, began, number = number)
    }
    /** It is with the core: what its bar says, and what followed. */
    private suspend fun sent(friend: Friend, events: List<YoEvent>, began: Session<YoClient>, c: YoClient, said: (String) -> Unit) {
        val went = System.currentTimeMillis()
        Lat.mark("send.end")
        // The bar says at once whether the hub has it; what the send brought along and the bookkeeping follow.
        // Still in the outbox (no connection, a limit, their key) it goes by itself: "Waiting to Send".
        val waits = c.sendWaits(sendTarget(friend.target))
        said(copy(waits?.text ?: ProductText.SENT_YO))
        if (waits != null) {
            listFriends()
            present { notice(it, friend.key, copy(waits.text), false) }
        } else showSent(friend)
        Lat.mark("sent.shown"); Lat.frame("sent")
        reportShortcutUsed(context, friend)
        noteWaiting(c)
        sessions.during(began.id) { recordStat(friend, true, went) }
        friend.user?.let { sentLater(it, c) }
        absorb(events, c)
        saveList(c)
        sessions.during(began.id) { if (vault.read("first-yo") == null) {
            vault.write("first-yo", byteArrayOf(1)); mutable.update { it.copy(firstYo = true) }
        } }
    }
    /** The banner tapped: its problem's own retry, else everything that waits goes again now, not after its backoff. */
    fun bannerTapped() { if (!Problems.retry()) retryNow() }
    /** What waits goes again now: the core's outbox, every bar's unsent Yos and media. */
    fun retryNow() {
        if (client == null) return
        repeater.now(); online.trySend(Unit)
        val targets = unsentYos.targets()
        command { targets.forEach { target -> sends.retry(target) }; media.retry() }
    }
    /** A tap on a bar that says "Not Sent · Tap to Retry": what waits for it goes now, no new Yo. */
    fun retryBar(friend: Friend) = command { sends.retry(friend.target); media.retry(friend.target) }
    /** What the widget says of a Yo kept for [target]: null, it is over. */
    private fun unsentSays(target: String): String? = synchronized(unsentYos) {
        when {
            target.isNotEmpty() && unsentYos.count(target) == 0 -> null
            target in unsentYos.offline() -> copy(ProductText.WAITING_TO_SEND)
            else -> copy(ProductText.NOT_SENT)
        }
    }
    private fun loadUnsent() { unsentYos.load(); unsentYos.keepRoom(); unsentYos.targets().forEach(::markUnsent) }
    /** The bar of `target` says "Not Sent · Tap to Retry" while a Yo or media for it waits after a failed try. */
    private fun markUnsent(target: String) {
        val friend = friendOf(target) ?: return
        // Also what was kept for a friend while only the name was known.
        val on = synchronized(unsentYos) { listOf(friend.target, friend.name).any(unsentYos::waits) || friend.target in mediaUnsent }
        present { unsent(it, friend.key, on) }
    }
    /** By what a Yo was kept for: a user, a group, or a name, while only that was known. */
    private fun friendOf(target: String): Friend? = state.value.friends.let { all ->
        all.firstOrNull { it.target == target } ?: all.firstOrNull { it.group == null && it.name == target }
    }
    private fun noteUndelivered(events: List<YoEvent>, c: YoClient) = undelivered.took(events, c).also { showUndelivered() }
    /** Something else went to `target` (at least into the core's outbox): once the hub has it, the line goes. */
    private fun sentLater(target: String, c: YoClient) {
        val kept = undelivered.of(c)
        if (kept == null || target !in kept.users()) return
        kept.sent(target)
        noteUndelivered(emptyList(), c)
    }
    private fun forgetUndelivered(user: String?) {
        val kept = undelivered.of(client)
        if (kept == null || user == null || user !in kept.users()) return
        kept.forget(user); showUndelivered()
    }
    /** Also after the list's refresh: a bar that came with it. */
    private fun showUndelivered(): Unit = synchronized(undeliveredLock) {
        val users = undelivered.of(client)?.users().orEmpty().toSet()
        val now = state.value.friends.filter { it.user in users && !it.blocked }.map { it.key }.toSet()
        val before = undeliveredShown
        undeliveredShown = now
        for (key in now - before) present { undelivered(it, key, true) }
        for (key in before - now) present { undelivered(it, key, false) }
    }
    /** A tap on "Not Delivered" asks, and sends nothing by itself. */
    fun askUndelivered(friend: Friend) { mutable.update { it.copy(undelivered = friend) } }
    fun undeliveredSeen() { mutable.update { it.copy(undelivered = null) } }
    /** The person's choice: what nobody got goes again, plain Yos as one. */
    suspend fun sendAgain(friend: Friend) {
        val c = client ?: return
        val user = friend.user ?: return
        click()
        val lock = sends.turn(friend)
        lock.withLock {
            fun failed(error: Exception) = sessions.ifNow(c) {
                Problems.report(Problems.problemOf(error).let { if (it == ProductProblem.FAILED) ProductProblem.NOT_SENT else it }, retry = ::retryNow)
            }
            try { sends.ready(c) } catch (e: Exception) { showSent(friend, copy(ProductText.NOT_SENT)); failed(e); return }
            // None: nothing was left to send (a tap before this one, another device).
            val again = undelivered.of(c)?.queueAgain(user, c) ?: return
            if (c !== client) return
            showUndelivered()
            val events = again.events.toMutableList()
            // What fails here goes later from the outbox. Should it end again, it comes back with its event.
            if (again.queued) try { events += c.deliver() }
                catch (e: YoException.Replaced) { throw e } catch (_: YoException) { }
            if (c !== client) return
            val error = again.error
            if (error is YoException.Replaced) throw error
            val waits = if (error == null) c.sendWaits(sendTarget(user))?.text else waitOf(error)?.text ?: ProductText.NOT_SENT
            when {
                waits == null -> showSent(friend)
                error == null -> { listFriends(); present { notice(it, friend.key, copy(waits), false) } }
                else -> showSent(friend, copy(waits))
            }
            if (error != null && waits == ProductText.NOT_SENT) failed(error)
            absorb(events, c)
            repeater.ask()
        }
    }
    /** Taken by the core, not by the hub yet (offline after sealing): "Waiting to Send" until it went. */
    private fun noteWaiting(c: YoClient) {
        if (c.waitingUnheld() > 0u) sessions.ifNow(c) { Problems.report(ProductProblem.WAITING, retry = ::retryNow) }
        repeater.ask()
    }
    /** A send's end on the bar: `sent` (Yo) or a failure's words from the core. */
    fun showSent(friend: Friend, failure: String? = null, kind: ListKind = ListKind.YO) {
        listFriends()
        present { time -> if (failure == null) sendFinished(time, friend.key, kind) else sendFailed(time, friend.key, failure) }
    }
    /** `time`: when the Yo happened (a received one's own sent time, a send's success), not when it is taken here;
     *  never past now nor before the one noted (`productLastYoNoted`). */
    private fun recordStat(friend: Friend, sent: Boolean, time: Long = System.currentTimeMillis()) {
        val now = System.currentTimeMillis()
        mutable.update { s -> s.copy(sent=s.sent+if(sent) 1 else 0,received=s.received+if(sent) 0 else 1,
            byFriend=s.byFriend+(friend.key to ((s.byFriend[friend.key] ?: 0)+1)),
            lastSent=if(sent) s.lastSent+(friend.key to uniffi.yo.productLastYoNoted(s.lastSent[friend.key], time, now)) else s.lastSent,
            lastReceived=if(sent) s.lastReceived else s.lastReceived+(friend.key to uniffi.yo.productLastYoNoted(s.lastReceived[friend.key], time, now))) }
    }
    private val notifications = YoNotifications(context, scope, sessions::isOver)
    /** A Yo shown on a bar while Yo is in front: the list plays its haptic (one per frame at most, as iOS). */
    val arrivals = kotlinx.coroutines.flow.MutableSharedFlow<Unit>(extraBufferCapacity = 1,
        onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST)
    private fun listKind(kind: MessageKind) = when (kind) {
        is MessageKind.Photo -> ListKind.PHOTO
        is MessageKind.Video -> ListKind.VIDEO
        else -> ListKind.YO
    }
    private fun arrival(friend: Friend, user: String?, kind: MessageKind, token: String, at: Long, bars: MutableList<ListChange>) {
        Lat.mark("arrival ${token.substringAfterLast('/')}"); Lat.frame("arrival")
        bars += ListChange.Received(friend.key, listKind(kind), token, if(friend.group != null) user else null)
        recordStat(friend, false, at)
        if (inFront && !catchingUp) { chime(); arrivals.tryEmit(Unit) }
    }
    private fun mergeContacts(friends: List<Friend>, contacts: Collection<YoContact>): List<Friend> =
        FriendRows(friends).also { rows -> contacts.forEach { if (it.user !in removedUsers) rows.merge(it, yoUser) } }.rows
    private fun mergeGroups(friends: List<Friend>, groups: List<YoGroup>): List<Friend> {
        var result = friends.filter { f -> f.group == null || groups.any { it.id == f.group && !it.left } }
        for (group in groups.filter { !it.left }) {
            val old = result.firstOrNull { it.group == group.id }
            val row = (old ?: Friend(name = group.name, color = nextColor(result), group = group.id))
                .copy(name = group.name.ifEmpty { copy(ProductText.GROUP) }, request = !group.accepted, alone = group.members.size <= 1)
            result = if (old == null) result + row else result.map { if (it.key == old.key) row else it }
        }
        return result
    }
    /** Nothing goes any more to a group this account is out of (left here or on another device, removed). */
    private fun forgetLeft(groups: List<YoGroup>) {
        val left = groups.filter { it.left }.map { "group:${it.id}" }.toSet()
        if (left.isEmpty()) return
        mutable.update { it.withoutLeft(left) }
        left.forEach(unsentYos::drop)
        command { media.drop(left) }
    }
    private var storedGroupsJob: Job? = null
    /** Fetches groups the account's storage holds that this device has not fetched yet (after a link); ignores errors. */
    @Synchronized private fun fetchStoredGroups(c: YoClient) {
        if (storedGroupsJob?.isActive == true || c !== client || c.storedGroups().isEmpty()) return
        storedGroupsJob = scope.launch(Dispatchers.IO) {
            val fetched = try { c.fetchStoredGroups(20u) } catch (e: CancellationException) { throw e } catch (_: Exception) { return@launch }
            if (fetched.isNotEmpty() && c === client) absorb(fetched, c)
        }
    }
    suspend fun refresh() {
        val c = client ?: return
        refreshLocal()
        if (c === client) { fetchStoredGroups(c); askNames(c) }
    }
    /** [asking]: whom something came from just now, the only ones that make a new request (as iOS). */
    private suspend fun refreshLocal(asking: Set<String> = emptySet()) = changes.withLock {
        val c = client ?: return@withLock
        // A vault let in since the start (a sibling sealed it the key): the copy of before goes now (issue #20).
        forgetRecoveryOnceVaulted(c)
        val contacts = try { allContacts(c) } catch (_: YoException.State) { return@withLock }
        val keptFriends = try { allFriends(c) } catch (_: YoException.State) { return@withLock }
        val groups = try { c.groups() } catch (_: YoException.State) { return@withLock }
        val contactsByUser = contacts.associateBy { it.user }
        val storage = keptFriends.map { it.user }.toSet()
        arrivedUsers -= storage // there now: missing later, they were removed
        fun gone(user: String?, blocked: Boolean, request: Boolean) = removedElsewhere(user, blocked, request, storage, arrivedUsers)
        val rows = FriendRows(state.value.friends.filter { !gone(it.user, it.blocked, it.request) })
        for (kept in keptFriends) {
            val old = rows.of(kept.user)
            val contact = contactsByUser[kept.user]
            val name = kept.name ?: contact?.handles?.firstOrNull() ?: old?.name ?: yoUser
            val row = old?.copy(name = name, blocked = kept.blocked, color = kept.color?.toInt() ?: old.color, bot = kept.bot)
                ?: Friend(name = name, color = kept.color?.toInt() ?: nextColor(rows.rows), user = kept.user, blocked = kept.blocked, bot = kept.bot)
            rows.put(row)
        }
        // The core keeps a friend removed on another device as a contact: no reason to bring the bar back.
        var friends = mergeContacts(rows.rows, contacts.filter {
            !gone(it.user, it.blocked, !it.accepted) && listed(it, listOfNotNull(rows.of(it.user)), asking) })
        keepNames(c, keptFriends, friends)
        friends = mergeGroups(friends, groups); forgetLeft(groups)
        // Removed or blocked on another device: nothing of theirs is kept.
        val listed = friends.filter { !it.blocked }.mapNotNull { it.user }.toSet()
        state.value.friends.filter { !it.blocked && it.user !in listed }.forEach { forgetUndelivered(it.user); if (it.user != null) unsentYos.drop(it.target) }
        mutable.update { it.copy(friends = friends, requestsOpen = c.requestsOpen()) }; listFriends(); persist()
    }
    /** Whoever the core made a contact by itself (a request said yes to, a service connected, someone written to) is in
     *  the account's storage without a name: it gets the list's name and color here, as an added one has them, so every
     *  other device shows it by name. The one place for all of them, also for those of before. */
    private fun keepNames(c: YoClient, kept: List<YoFriend>, friends: List<Friend>) {
        val rows = friends.associateBy { it.user }
        var changed = false
        for (friend in kept) {
            val row = rows[friend.user]?.takeIf { nameDue(friend, it, yoUser) } ?: continue
            try { c.setFriend(friend.user, storableName(row.name), row.color.toUByte()); changed = true }
            catch (e: Exception) { if (e is YoException.Replaced) throw e; if (!StorageFull.failed(e)) android.util.Log.w("Yo", "name not kept: ${e::class.simpleName}") }
        }
        if (changed) command { if (c === client) store(c) }
    }
    private val askedNames = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    /** Kept without a name by a device of before, and nothing here knows it: the hub is asked, once a start (as iOS). */
    private fun askNames(c: YoClient) {
        val due = state.value.friends.filter { it.user != null && it.name == yoUser && !it.request && !it.gone && askedNames.add(it.user) }
        if (due.isEmpty()) return
        scope.launch(Dispatchers.IO) {
            val names = due.associate { it.user!! to runCatching { c.whois(it.user) }.getOrNull()?.username }.filterValues { !it.isNullOrBlank() }
            if (names.isEmpty() || c !== client) return@launch
            changes.withLock { mutable.update { s -> s.copy(friends = s.friends.map { f -> names[f.user]?.takeIf { f.name == yoUser }?.let { f.copy(name = it) } ?: f }) } }
            refreshLocal()
        }
    }
    /** Updates one friend from `contact` without scanning the whole contact list. */
    private suspend fun refreshContact(friend: Friend, blocked: Boolean? = null) = changes.withLock {
        val c = client ?: return@withLock
        forgetRecoveryOnceVaulted(c)
        val contact = try { friend.user?.let { c.contact(it) } } catch (_: YoException.State) { return@withLock }
        var friends = state.value.friends
        if (contact != null) friends = mergeContacts(friends, listOf(contact))
        else if (blocked != null) friends = friends.map { if (it.key == friend.key) it.copy(blocked = blocked) else it }
        mutable.update { it.copy(friends = friends, requestsOpen = c.requestsOpen()) }; listFriends(); persist()
    }
    /** Updates groups from `groups` without scanning contacts or friends. */
    private suspend fun refreshGroups() = changes.withLock {
        val c = client ?: return@withLock
        forgetRecoveryOnceVaulted(c)
        val groups = try { c.groups() } catch (_: YoException.State) { return@withLock }
        val friends = mergeGroups(state.value.friends, groups); forgetLeft(groups)
        mutable.update { it.copy(friends = friends, requestsOpen = c.requestsOpen()) }; listFriends(); persist()
    }
    private fun eventUsers(events: List<YoEvent>): List<String> = events.mapNotNull {
        when (it) {
            is YoEvent.NewChat -> it.user
            is YoEvent.Message -> it.user
            is YoEvent.Profile -> it.user
            is YoEvent.IdentityChanged -> it.user
            is YoEvent.GroupMessage -> it.user
            is YoEvent.ConnectionChanged -> it.user
            is YoEvent.Sent -> it.user
            is YoEvent.GroupChanged, is YoEvent.DeviceAdded, is YoEvent.NotSent -> null
        }
    }.distinct()
    /** `shown`: runs once the Yos are on their bars (and before the list's refresh), also when nothing arrived. */
    suspend fun absorb(events: List<YoEvent>, source: YoClient? = client, shown: (() -> Unit)? = null) {
        val noted = source == null || source !== client || noteUndelivered(events, source)
        if (events.isEmpty() || source == null || source !== client) { shown?.invoke(); return }
        val c = source
        for (event in events) when (event) {
            is YoEvent.Message -> Push.arrived(context, event.sentAtMs.toLong())
            is YoEvent.GroupMessage -> Push.arrived(context, event.sentAtMs.toLong())
            else -> Unit
        }
        val profiles = events.filterIsInstance<YoEvent.Profile>().associate { it.user to it.name }
        val cachedContacts = HashMap<String, YoContact?>()
        fun readContacts(users: List<String>): Map<String, YoContact> {
            val result = LinkedHashMap<String, YoContact>()
            for (user in users) {
                val contact = if (user in cachedContacts) {
                    cachedContacts[user]
                } else {
                    c.contact(user).also { cachedContacts[user] = it }
                }
                if (contact != null) result[user] = contact
            }
            return result
        }
        changes.withLock {
            if (source !== client) return
            for (event in events) when (event) {
                is YoEvent.Message -> { removedUsers.remove(event.user); arrivedUsers += event.user }
                is YoEvent.NewChat -> { removedUsers.remove(event.user); arrivedUsers += event.user }
                is YoEvent.Sent -> { removedUsers.remove(event.user); arrivedUsers += event.user }
                else -> Unit
            }
            // A Yo from someone already on the list shows at once; the list's refresh (core lists, the encrypted
            // save) comes after it, not before (it cost 30-60 ms of every arrival).
            val senders = events.mapNotNull {
                when (it) {
                    is YoEvent.Message -> it.user
                    is YoEvent.GroupMessage -> it.user
                    else -> null
                }
            }.distinct()
            if (senders.isNotEmpty()) {
                val contacts = try { readContacts(senders) } catch (_: YoException.State) { emptyMap() }
                onBars { bars, news -> for (event in events) arrive(event, profiles, contacts, bars, news) }
            }
        }
        shown?.invoke()
        Lat.mark("absorb.refresh")
        // Only Yos, group Yos and sends of rows already on the list: just their users are read again (one contact
        // each). Anything else (a new chat, a profile, a key or group change) refreshes the whole list, a page at a
        // time, as before.
        val listed = state.value.friends.mapNotNull { it.user }.toSet()
        val listedGroups = state.value.friends.mapNotNull { it.group }.toSet()
        val light = events.all {
            (it is YoEvent.Message && it.user in listed) ||
                (it is YoEvent.Sent && it.user in listed) ||
                (it is YoEvent.GroupMessage && it.group in listedGroups) || it is YoEvent.NotSent
        }
        val users = eventUsers(events)
        var contacts: Map<String, YoContact>? = null
        if (light) {
            changes.withLock {
                if (c !== client) return
                // As refresh() does each time: a vault let in since drops the copy of before.
                forgetRecoveryOnceVaulted(c)
                contacts = try { readContacts(users) } catch (_: YoException.State) { null }
                contacts?.let { read ->
                    val friends = mergeContacts(state.value.friends, broughtBy(events, read.values, listed))
                    mutable.update { it.copy(friends = friends, requestsOpen = c.requestsOpen()) }; listFriends(); persist()
                }
            }
        } else refreshLocal(asking(events))
        Lat.mark("absorb.refreshed")
        changes.withLock {
            if (c !== client) return
            val resolved = contacts ?: try { readContacts(users) } catch (_: YoException.State) { emptyMap() }
            onBars { bars, news -> for (event in events) {
                if(event is YoEvent.Profile) bars += ListChange.SenderNamed(event.user, event.name)
                // The hub lists a device more (this account's own: one of its devices, as Signal tells of a linked one).
                if (event is YoEvent.DeviceAdded) scope.launch(Dispatchers.IO) {
                    // The hub not reachable just now: told all the same, a device more is never kept quiet.
                    try { tellOfDevice(c) } catch (e: CancellationException) { throw e }
                    catch (_: Exception) { if (c === client) mutable.update { it.withDevice() } }
                }
                if (event is YoEvent.ConnectionChanged) mutable.update { it.copy(connectionsChanged = it.connectionsChanged + 1) }
                if (event is YoEvent.Sent) {
                    // The contact merge above mirrors the core’s accepted contact before presenting its sent bar.
                    state.value.friends.firstOrNull { it.user == event.user }?.let { friend ->
                        if (!seen.first("sent/${friend.target}/${event.sentAtMs}")) return@let
                        showBars(bars) // what came before it
                        showSent(friend, kind = when (event.kind) {
                            is MessageKind.Photo -> ListKind.PHOTO
                            is MessageKind.Video -> ListKind.VIDEO
                            else -> ListKind.YO
                        })
                        recordStat(friend, true, minOf(event.sentAtMs, Long.MAX_VALUE.toULong()).toLong())
                        seen.counted("sent/${friend.target}/${event.sentAtMs}")
                    }
                }
                if (event is YoEvent.IdentityChanged) {
                    val friend = state.value.friends.firstOrNull { it.user == event.user }
                    if (friend != null) mutable.update { s -> s.copy(friends = s.friends.map { if (it.key == friend.key) it.copy(keyChanged = true) else it },
                        keyChanged = KeyChange(friend, resolved[event.user]?.unconfirmed == true)) }
                }
                arrive(event, profiles, resolved, bars, news)
            } }
        }
        // Only then does the core forget them. Mostly at once; Android may need a moment to make room.
        notifications.posted()
        changes.withLock {
            if (c !== client) return
            persist(); c.acknowledge(if (noted) events else events.filter { it !is YoEvent.NotSent })
        }
        showUndelivered()
        media.wake()
    }
    /** Threads shown in this app (a user id, or "group:" and a group id): this account's other devices clear their
     *  notifications of them, through the newest message the core received (Sync Read, spec 3.2). */
    private fun markSeen(c: YoClient, targets: Collection<String>) {
        if (targets.isEmpty()) return
        val threads = targets.map { it.removePrefix("group:") }.distinct()
        scope.launch(Dispatchers.IO) { runCatching { c.markSeen(threads) } }
    }

    /** What another device of this account showed: its Yos no longer wait for a look here, saved at once (the core gives
     *  a mark once), and its notifications go too. */
    private suspend fun clearSeen(c: YoClient) {
        val seen = runCatching { c.takeSeen() }.getOrNull().orEmpty()
            .map { (if (it.thread.length == 64) "group:${it.thread}" else it.thread) to it.throughMs.toLong() }
        if (seen.count { (thread, through) -> unseen.seen(thread, through) } > 0) saveList(c)
        if (seen.count { (thread, through) -> notifications.clearSeen(thread, through) } > 0) saveList(c)
    }

    /** What `work` collects is notified and goes on the bars at its end, in one call: each hands back the whole list, and
     *  after many Yos at once one per Yo took many seconds (#54). Under `changes`, with the client looked at. */
    private suspend inline fun onBars(work: (MutableList<ListChange>, MutableList<YoNews>) -> Unit) {
        val of = sessionId
        val bars = mutableListOf<ListChange>(); val news = mutableListOf<YoNews>()
        try { work(bars, news) } finally { try { notifications.show(news, of) } finally { showBars(bars) } }
    }
    private fun showBars(bars: MutableList<ListChange>) {
        if (bars.isEmpty()) return
        val changes = bars.toList(); bars.clear()
        present { all(it, changes) }
    }
    /** A message event's Yo for its bar (once: `seen`), its media expected, a notification in the background. */
    private suspend fun arrive(event: YoEvent, profiles: Map<String, String>, contacts: Map<String, YoContact>,
                               bars: MutableList<ListChange>, news: MutableList<YoNews>) {
        val user = when (event) { is YoEvent.Message -> event.user; is YoEvent.GroupMessage -> event.user; else -> return }
        val group = (event as? YoEvent.GroupMessage)?.group
        val friends = state.value.friends
        val friend = friends.firstOrNull { if (group != null) it.group == group else it.user == user } ?: return
        val at = when (event) { is YoEvent.Message -> event.sentAtMs; is YoEvent.GroupMessage -> event.sentAtMs; else -> return }
        val kind = when (event) { is YoEvent.Message -> event.kind; is YoEvent.GroupMessage -> event.kind; else -> return }
        if (friend.blocked) return
        val id = "${friend.target}/$user/$at"
        // First save the media descriptor; an unsuccessful save leaves the event in the Rust journal.
        media.expect(id, friend.target, user, kind, at.toLong())
        val first = seen.first(id)
        if (!first && !seen.handedAgain(id)) return
        val contact = contacts[user]
        val sender = friends.firstOrNull { it.user == user }
        val name = profiles[user]?.takeIf { it.isNotBlank() }
            ?: contact?.name?.takeIf { it.isNotBlank() }
            ?: contact?.handles?.firstOrNull()
            ?: sender?.name?.takeUnless { it == yoUser }
        val sentAt = minOf(at, Long.MAX_VALUE.toULong()).toLong()
        if (first) {
            // Before its bar shows it; saved with the list, before the core forgets it (`absorb`).
            unseen.add(UnseenYo(id, friend.target, user, sentAt, listKind(kind), name))
            if (group != null) strangerNamed(user, name, sender != null)?.let { bars += it }
            arrival(friend, user, kind, id, sentAt, bars)
            seen.counted(id)
            if (name == null) crashes.countNotificationFallback(if (group == null) "unknownSender" else "unknownGroupSender")
        }
        if (!inFront) news += YoNews(friend.target, id, listKind(kind), friend, name, user, sender?.color,
            client?.userId(), friends.asSequence().filter { it.shortcutEligible }.indexOf(friend))
    }
    fun click() {
        val audio = context.getSystemService(android.media.AudioManager::class.java)
        if(audio.ringerMode == android.media.AudioManager.RINGER_MODE_NORMAL)
            audio.playSoundEffect(android.media.AudioManager.FX_KEY_CLICK)
    }
    /** The Yo sound, loaded once: a MediaPlayer made per arrival prepared on the main thread (~30-40 ms on the A34),
     *  exactly while the bar flashed. SoundPool plays from memory, from any thread, at most the core's limit at once. */
    private val sounds by lazy {
        val pool = android.media.SoundPool.Builder().setMaxStreams(productSoundLimit().toInt().coerceAtLeast(1))
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION).build())
            .build()
        pool to pool.load(context, R.raw.yo, 1)
    }
    fun preloadSound() { scope.launch(Dispatchers.IO) { sounds } }
    private fun chime() {
        val (pool, yo) = sounds
        pool.play(yo, 1f, 1f, 1, 0, 1f)
    }
    suspend fun answer(friend: Friend, yes: Boolean, block: Boolean = false) {
        val c = client ?: return
        if (yes) absorb(friend.group?.let { c.acceptGroup(it) } ?: c.accept(friend.target), c)
        else if (friend.group != null) absorb(c.leaveGroup(friend.group), c)
        else if (block) c.setBlocked(friend.target, true) else c.decline(friend.target)
        if (!yes && !block) remove(friend)
        if (block) forgetUndelivered(friend.user)
        if (friend.group != null) refreshGroups()
        else if (yes) refreshLocal() // a contact now: kept with its name (`keepNames`)
        else refreshContact(friend, blocked = true.takeIf { block })
    }
    suspend fun remove(friend: Friend) {
        forgetUndelivered(friend.user)
        unsentYos.drop(friend.target)
        // Out of the core under the list's lock: a refresh running with the storage read before would put them back
        // (`keepNames`). Their Yos nobody saw go with the bar (`listFriends`).
        changes.withLock { friend.user?.let { client?.removeFriend(it); removedUsers.add(it); arrivedUsers.remove(it) }; mutable.update { it.copy(friends = it.friends.filter { f -> f.key != friend.key }) }; listFriends(); persist() }
        client?.let(::store)
    }
    suspend fun block(friend: Friend, blocked: Boolean) { client?.setBlocked(friend.target, blocked); if (blocked) forgetUndelivered(friend.user); refreshContact(friend, blocked = blocked); client?.let(::store); media.wake() }
    suspend fun report(friend: Friend, reason: ReportReason) { if (TestLab.isRunning(context)) return; client?.report(friend.target, reason, InstallId.current(context)) }
    suspend fun createGroup(name: String, members: List<String>) {
        val c = client ?: return
        val made = c.createGroup(utf8Limit(name.trim(), 32), members)
        absorb(made.events, c); if (c !== client) return; refreshGroups()
        // Its first Yo goes to the members: "Sent Yo", then the bar rises. Made empty: no Yo, it waits at the bottom.
        if (members.isNotEmpty()) state.value.friends.firstOrNull { it.group == made.id }?.let { bar -> command { send(bar) } }
        val names=members.mapNotNull { id -> state.value.friends.firstOrNull { it.user==id }?.name }
        val line=context.getString(R.string.ui_made,state.value.username.orEmpty(),name.trim())
        val sentence=if(names.isEmpty()) line else context.getString(R.string.with_members,line,listed(names))
        groupNotice(c,made.id,sentence,names,listOf(name.trim()))
    }
    /** "MIA, NOAH and ZOE": at most four by name, then "and 3 more". */
    private fun listed(names: List<String>): String {
        val shown = if (names.size > 4) names.take(3) else names
        val more = names.size - shown.size
        val rest = if (more > 0) listOf(context.resources.getQuantityString(R.plurals.more_members, more, more)) else emptyList()
        return android.icu.text.ListFormatter.getInstance().format(shown + rest)
    }
    /** The most members of a group: the hub's limit, asked now and given to the client; not answered: the one it has. */
    fun groupSize(): Int {
        val c = client ?: return GROUP_SIZE
        runCatching { c.setGroupSize(hubGroupSize(PublicTransport(8, transport::publicGet))) }
        return knownGroupSize()
    }
    /** The one the client has, from the hub's last answer: what a sheet begins with. */
    fun knownGroupSize(): Int = client?.let { c -> runCatching { c.groupSize().toInt() }.getOrNull() } ?: GROUP_SIZE
    /** Whether a group of [members] reaches some of them only later (strangers past the hub's limit). */
    fun groupWaits(members: List<String>): Boolean =
        members.size > GROUP_SIZE && runCatching { client?.groupWaits(members) }.getOrNull() == true
    suspend fun groupMembers(friend: Friend) = client?.groups()?.firstOrNull { it.id == friend.group }?.members.orEmpty()
    /** Adds whoever of [users] can go in, in one change told in one picture; who could not, and why. Thrown: nobody was added. */
    suspend fun groupAdd(friend: Friend, users: List<String>): List<LeftOut> {
        val c = client ?: return emptyList()
        val group = friend.group ?: return emptyList()
        val done = try { c.addEachToGroup(group, users) } catch (e: YoException.Refused) {
            // The hub's limit may have come lower meanwhile: asked, then once more by it.
            val before = knownGroupSize()
            if (e.status.toInt() != 400 || groupSize() == before) throw e
            c.addEachToGroup(group, users)
        }
        absorb(done.events, c); if (c !== client) return emptyList(); refreshGroups()
        if (done.added.isNotEmpty()) {
            val known = state.value.friends.filter { it.group == null && it.user != null }.associate { it.user to it.name }
            val names = done.added.map { known[it] ?: context.getString(R.string.group_unknown_member) }
            // They are in: a picture that does not go is no failure to add them.
            try { groupNotice(c, group, context.getString(R.string.member_added, state.value.username.orEmpty(), listed(names), friend.name), names, listOf(friend.name)) }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) { if (e is YoException.Replaced) throw e; Problems.report(e) }
        }
        return done.leftOut
    }
    suspend fun groupChange(friend: Friend, rename: String? = null, remove: List<String> = emptyList()) {
        val c = client ?: return
        val group = friend.group ?: return
        val events = if (rename != null) c.renameGroup(group, utf8Limit(rename.trim(), 32)) else c.removeFromGroup(group, remove)
        absorb(events, c); if (c !== client) return; refreshGroups()
        if(rename!=null) groupNotice(c,group,context.getString(R.string.ui_renamed_the_group_to,state.value.username.orEmpty(),rename),emptyList(),listOf(rename))
        else remove.forEach { id ->
            val name=state.value.friends.firstOrNull { it.user==id }?.name ?: context.getString(R.string.group_unknown_member)
            groupNotice(c,group,context.getString(R.string.member_removed,state.value.username.orEmpty(),name,friend.name),listOf(name),listOf(friend.name))
        }
    }
    /** The groups (as targets) being left right now. */
    private val leaving: MutableSet<String> = java.util.concurrent.ConcurrentHashMap.newKeySet()
    /** Out of a group: whoever else is in it is told first (at most half a minute; a member who left sends nothing), with
     *  nobody else it ends at once. A failure is thrown, the group stays. */
    suspend fun leaveGroup(friend: Friend) {
        val c = client ?: return
        val group = friend.group ?: return
        leaving += friend.target
        try {
            mutable.update { it.withoutLeft(setOf(friend.target)) }
            leaveInOrder(
                ask = { c.leavingGroup(group).also { absorb(it.events, c) }.how },
                tell = {
                    val id = groupNotice(c, group, context.getString(R.string.ui_left,state.value.username.orEmpty(),friend.name),emptyList(),listOf(friend.name))
                    if (id != null) for (i in 0 until 60) { if (!media.isWaiting(id)) break; delay(500) }
                },
                leave = { absorb(c.leaveGroup(group), c) },
            )
            if (c === client) refreshGroups()
        } finally { leaving -= friend.target }
    }
    /** Null with nobody else in it: nobody to tell; or once [c], the account it happened in, is signed out. */
    private suspend fun groupNotice(c: YoClient, group: String,text: String,users: List<String>,groups: List<String>): String? =
        try {
            if (c !== client || (c.groups().firstOrNull { it.id == group }?.members?.size ?: 2) <= 1) null
            else media.stageCard(context,c,"group:$group",text,users+state.value.username.orEmpty(),groups)
        } catch (e: CancellationException) { throw e } catch (e: Exception) { if (c === client) throw e; null }
    // Help goes by the install id alone, signed in or not.
    fun feedback(text: String) = if (TestLab.isRunning(context)) Unit else helpSend(transport, InstallId.current(context), utf8Limit(text.trim(), 2000), BuildConfig.VERSION_NAME)
    /** Null until this install has an id: no thread to read yet. */
    fun supportThread() = InstallId.existing(context)?.let { helpThread(transport, it) }
    fun supportRead(through: ULong) {
        InstallId.existing(context)?.let { helpRead(transport, it, through) }
        supportRevision.incrementAndGet()
        mutable.update { it.copy(supportUnread = false) }
    }
    private val supportRevision = java.util.concurrent.atomic.AtomicLong()
    /** Whether the Yo team answered since the chat was last read (iOS `refreshSupport`); offline keeps the last answer. */
    fun refreshSupport() = scope.launch(Dispatchers.IO) {
        val revision = supportRevision.get()
        val unread = try { (supportThread()?.unread ?: 0u) > 0u } catch (e: CancellationException) { throw e } catch (_: Exception) { return@launch }
        if (revision == supportRevision.get()) mutable.update { it.copy(supportUnread = unread) }
    }
    val crashes = CrashReports(context, transport)

    suspend fun settings(left: Boolean = state.value.leftHanded, requests: Boolean = state.value.requestsOpen) {
        if (requests != state.value.requestsOpen) client?.setRequestsOpen(requests)
        changes.withLock { mutable.update { it.copy(leftHanded = left, requestsOpen = requests) }; persist() }
    }
    suspend fun undoSettings(friend: Friend, on: Boolean, seconds: Int) = changes.withLock {
        mutable.update { it.copy(friends = it.friends.map { f -> if (f.key == friend.key) f.copy(undo = on, undoSeconds = productUndoSeconds(seconds.toDouble()).toInt()) else f }) }; persist()
    }
    suspend fun security() = client?.securityStatus()
    /** Read from the contact and encryption pages' own coroutines, outside [scope]: a core error (a closed client)
     *  goes where [command]'s do and shows no details, never escapes into the screen. */
    suspend fun contact(friend: Friend): ContactDetails? {
        val began=sessions.now ?: return null
        val c=began.client
        return try {
            val contact = friend.user?.let { c.contact(it) }
            val number = friend.user?.takeIf { contact!=null }?.let { codeOrNone { c.safetyNumber(it) } }
            ContactDetails(contact,friend.user?.let { c.accountKeyOf(it) },
                number,friend.user?.let { c.sessionsWith(it) }.orEmpty(),
                friend.user?.takeIf { number!=null }?.let { codeOrNone { c.safetyCode(it) } })
        } catch (e: CancellationException) { throw e } catch (e: Exception) { failed(e, began.id); null }
    }
    /** Verified only when the code scanned off the contact's screen matches (spec 2.3). */
    suspend fun verifyScan(friend: Friend, scanned: ByteArray): Boolean {
        val c = client ?: return false
        if (!c.safetyCodeMatches(friend.target, scanned)) return false
        c.setVerified(friend.target, true); refreshContact(friend); media.confirmed(friend.target); return true
    }
    suspend fun verify(friend: Friend, verified: Boolean) { client?.setVerified(friend.target, verified); refreshContact(friend); media.confirmed(friend.target) }
    /** Their new key confirmed: what waited for it goes, without a tap. */
    suspend fun confirm(friend: Friend) { client?.confirmIdentity(friend.target); refreshContact(friend); media.confirmed(friend.target); repeater.ask() }
    suspend fun icon(name: String?) {
        // The names iOS uses (its alternate icons), so the choice syncs between both.
        val aliases = mapOf<String?,String>(null to "Default", "Negative" to "Negative", "Original" to "Original", "OG2014" to "OG2014", "Lilac2015" to "Lilac2015")
        val selected = aliases[name] ?: return
        val manager = context.packageManager
        fun component(value: String) = android.content.ComponentName(context.packageName, "app.justyo.android.${value}Icon")
        manager.setComponentEnabledSetting(component(selected), android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_ENABLED, android.content.pm.PackageManager.DONT_KILL_APP)
        aliases.values.filter { it != selected }.forEach { value -> manager.setComponentEnabledSetting(component(value), android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_DISABLED, android.content.pm.PackageManager.DONT_KILL_APP) }
        // The share sheet's names belong to the launcher alias they were published under: disabling it removed them
        // all (the share sheet showed no name until the friends changed). Published again under the new one.
        syncShortcuts(context, state.value.friends)
        client?.setAppIcon(name)
        mutable.update { it.copy(appIcon = name) }
        changes.withLock { persist() }
        client?.let(::store)
    }
    /** This device waits for another one of the account to let it into the vault: how many friends only it has; null: it does not. */
    fun waitsForDevice(): Int? = client?.waitsForDevice()?.toInt()
    /** Account Backup (iOS AccountSyncRow): when Yo's server last held all of it (ms), null while a change waits to go
     *  up; throws while there is no account or it can't be read. */
    fun backupSavedAt(): Long? = (client ?: error("signed out")).storageSavedAt()?.toLong()
    /** Backs the account up now; false if that failed. */
    fun backUpNow(): Boolean = runCatching { (client ?: error("signed out")).writeStorage() }.isSuccess
    suspend fun deleteAccount() {
        val began = sessions.now ?: return
        began.client.deleteAccount()
        signOut(change = "delete", only = began.id)
    }
    /**
     * `byPerson`: the person signed out, so the synced item is marked (no automatic sign-in until they sign in);
     * `change`: what Block Store is to do, kept until it did (`settleSynced`). `replaced`: another phone took the
     * account, which this one never takes back by itself (iOS: `SyncedAccount.left`). `only`: `Sessions.signOut`.
     */
    suspend fun signOut(byPerson: Boolean = false, replaced: Boolean = false, change: String? = "signedOut".takeIf { byPerson },
        only: Long? = null) = sessions.signOut(only) {
        // From "Can't Open Your Account": the state may still open one day, so it goes aside first. Not moved: nothing
        // is signed out, and this says so.
        if (state.value.broken && client == null) file.setAside()
        client?.userId()?.let { user ->
            if (change != null) vault.write("synced-pending", "$change $user".toByteArray())
            if (replaced) vault.write("left", user.hexBytes())
        }
        // First the end, then what there is goes: work of the session still under way keeps and shows nothing after this
        // (`Sessions.during`, `YoShade.came`).
        val ended = sessions.now?.id
        val old = sessions.end(); passkeyBackup = false; ended?.let(RoundTrip.shared::signedOut)
        notifications.clear()
        if (replaced) replacedNote.keep(old?.removedAsInactive() == true,
            unsentYos.numbers().values.sumOf { it.size } + (old?.let { media.unsentOf(it.userId()) + it.unsentYos().toInt() } ?: 0))
        else replacedNote.over()
        hubTook()
        doorKey = null // a recovery key shown once, gone with the account (issue #20)
        Push.unregister(context) // the push service forgets this install too (UnifiedPush); the hub is told below
        listening?.cancel(); listening = null; repeater.stop(); storedGroupsJob?.cancel(); storedGroupsJob = null; syncing = Mutex()
        sessions.clearing { unsentYos.clear(); Problems.clear() }
        // The hub told to stop waking this phone while the state is there, confirmed (at most 10 s); else the state is
        // kept aside below and asks again until it is (`PushOff`).
        val pushCleared = old == null ||
            withTimeoutOrNull(10_000) { scope.async(Dispatchers.IO) { old.pushOff() }.await() } == true
        registeredPush = null; pushSession.value = null; pushRefused.value = false; push.signedOut()
        old?.shutdown()
        changes.withLock {
            if (!pushCleared) vault.read("state-key")?.let { pushOff.park(file.path, it) }
            media.clear(); synchronized(unsentYos) { mediaUnsent.clear() } // it tells of its own until then
            file.delete(vault.read("state-key"))
            synchronized(undeliveredLock) { sessions.clearing {
                removed.close(); vault.clear(); passkeyBackup = false; undeliveredShown = emptySet()
                seen.clear(); unseen.clear(); removedUsers.clear(); arrivedUsers.clear(); askedNames.clear(); clearTemporaryMedia()
                synchronized(listLock) {
                    listJob?.cancel();unseenJob?.cancel();orderSave?.cancel();displayedOrder=emptyList();list=YoList()
                    val replacedText = if (replaced) replacedNote.text(context) else null
                    mutable.value=AppState(loading=false, googleBackup=backupWanted(), error=replacedText)
                }
            } }
        }
        syncShortcuts(context, emptyList())
        Problems.clear() // what its last uploads ended with meanwhile (`MediaQueue.missed`)
        settleSynced()
    }
    private fun clearTemporaryMedia() {
        context.cacheDir.listFiles().orEmpty().filter { file ->
            listOf("view-", "capture-", "prepared-").any { prefix -> file.name.startsWith(prefix) }
        }.forEach { it.delete() }
    }
    /** What was picked, for as long as Yo may read it there; after that its copy does. */
    private val sources = java.util.concurrent.ConcurrentHashMap<String, android.net.Uri>()
    /** Tapped to go to [friend]: noted, with an encrypted copy ([MediaQueue.begin]). Null: the account is another one now. */
    suspend fun begin(friend: Friend, uri: android.net.Uri, fromCamera: Boolean, session: Long, pick: String? = null): String? {
        val recording = uri.path?.takeIf { fromCamera && uri.scheme == "file" }?.let { File(it) }
        try {
            val c = clientOf(session)
            if (c == null) { recording?.delete(); return null }
            val video = context.contentResolver.getType(uri)?.startsWith("video/") == true || uri.path?.endsWith(".mp4") == true
            // Too long, or none this phone can open: said now, with no copy made of it.
            if (video) MediaFiles.facts(context, uri, fromCamera)
            return media.begin(c, friend.target, video, pick?.let { "$it $uri" }, recording) {
                context.contentResolver.openInputStream(uri) ?: throw java.io.FileNotFoundException()
            }.also { if (recording == null) sources[it] = uri }
        } catch (e: Exception) { recording?.delete(); throw e }
    }
    /** All of them noted before the first is made. */
    suspend fun makeAndSend(friend: Friend, uris: List<android.net.Uri>, fromCamera: Boolean, session: Long, pick: String?) {
        val c = clientOf(session) ?: return
        val begun = mutableListOf<String>()
        val failed = try { eachOne(uris) { uri -> begin(friend, uri, fromCamera, session, pick)?.let { begun += it } }; null }
            catch (e: CancellationException) { throw e } catch (e: Exception) { e }
        // Left before they were noted.
        if (!onTop) left()
        eachOne(begun) { id -> media.make(c, id, held = true, { foreground }, ::made); sources -= id }
        failed?.let { throw it }
    }
    private suspend fun made(item: Making): PreparedMedia {
        val copy = File(context.cacheDir, "prepared-${item.id}")
        try {
            val uri = sources[item.id] ?: android.net.Uri.fromFile(media.source(item, copy))
            return if (item.video) MediaFiles.video(context, uri, fromCamera = item.camera) else openPhoto(context, uri)
        } finally { copy.delete() }
    }
    internal suspend fun remake() = media.remake({ foreground }, ::made)
    private suspend fun refreshMedia() {
        val received = media.received()
        mutable.update { it.copy(media = received) }
        val c = client
        val listed = state.value.friends.mapNotNull { it.user }.toSet()
        // A member who is no friend stands in no row: the core has their name.
        fun name(user: String) = if (user in listed) null else try {
            c?.contact(user)?.let { contactName(null, it.handles.firstOrNull(), it.name, "") }
        } catch (_: YoException) { null }
        val named = state.value.friends.filter { it.group != null }.mapNotNull { MediaQueue.newestSender(received, it.target) }
            .distinct().mapNotNull { strangerNamed(it, name(it), it in listed) }
        present { time -> all(time, named + state.value.friends.flatMap { friend -> listOfNotNull(
            ListChange.MediaChanged(friend.key,
                received.filter { it.target == friend.target }.map { if(it.video) ListKind.VIDEO else ListKind.PHOTO }),
            // Kept from before a restart, no Yo told the list who sent it: the newest one's sender (a known one stays).
            if (friend.group == null) null else MediaQueue.newestSender(received, friend.target)?.let { ListChange.MediaSender(friend.key, it) },
        ) }) }
    }
    fun clearMessage(message: String) { mutable.update { it.copy(
        error=it.error.takeUnless { text -> text==message },notice=it.notice.takeUnless { text -> text==message }) } }
    fun clearError() { mutable.update { it.copy(error = null, notice = null, firstYo = false) } }
    fun emptyGroupSeen() { mutable.update { it.copy(emptyGroup = null) } }
    fun keyChangeSeen() { mutable.update { it.copy(keyChanged = null) } }
    companion object {
        private const val FEATURES_REFRESH_MS = 24L * 60 * 60 * 1000
        private const val PASSKEY_PENDING = "passkey-pending"
        private const val PASSKEY_BEFORE = "passkey-before"
        private const val PASSKEY_SETTLED = "passkey-settled"
        private const val PASSKEY_NONE = "passkey-none"
        private const val KEY_CONFIRMING = "recovery-confirming"
        /** The thread of "You may have received a Yo", shown when a push's inbox sync failed. */
        const val FALLBACK = "yo-fallback"
        /** Set once Google Play's answer about this install's referrer was final (`readInstallReferrer`). */
        const val REFERRER_READ = "install-referrer-read"
        /** A failed one-time sign-in that is tried again later, not dropped: a network error, a busy hub, a save. */
        fun keepsPendingSignIn(error: Exception) = error is YoException && retryLater(error) || storageInTheWay(error)

        /** An old install's sign-in to keep (`migrate`): its name, and its account key or else its recovery key. */
        fun pendingSignIn(username: String?, identity: LegacyIdentity?, recovery: String?): SyncedItem? {
            if (username == null || (identity == null && recovery == null)) return null
            val seed = identity?.ed25519 == true
            return SyncedItem(username, byteArrayOf(), identity?.secret ?: byteArrayOf(), false, recovery != null, null,
                null, recovery, null, if (seed) null else syncedItemVersion(), null)
        }
        fun nextColor(friends: List<Friend>): Int = (0..7).minBy { color -> friends.count { it.color % 8 == color } }
        fun decodeUrl(text: String): ByteArray = Base64.decode(text, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
        fun encode(data: ByteArray): String = Base64.encodeToString(data, Base64.NO_WRAP)
        fun decode(text: String): ByteArray = Base64.decode(text, Base64.DEFAULT)
    }
}
/** The code to compare, or none until the contact's key is here. The page says so
 *  and keeps all else; a client that is over is still told of. */
internal fun <T> codeOrNone(ask: () -> T): T? = try { ask() } catch (e: YoException) {
    if (e is YoException.Replaced || e is YoException.Closed) throw e
    null
}
class ContactDetails(val contact: YoContact?, val accountKey: String?, val safetyNumber: String?, val sessions: List<YoSession>,
    /** The safety number's QR code payload (Signal's scannable form). */
    val safetyCode: ByteArray?)
/** The name on a contact's bar: the one it has, else its username, else its profile's; [placeholder] only until one of them
 *  is known. */
internal fun contactName(old: String?, handle: String?, profile: String?, placeholder: String): String =
    listOf(old, handle, profile).firstOrNull { !it.isNullOrBlank() && it != placeholder } ?: placeholder
/** [name] as the account's storage takes it (up to 64 bytes, as iOS); none: the contact is kept by its user id alone. */
internal fun storableName(name: String): String? =
    name.takeIf { it.isNotBlank() && it.toByteArray().size <= 64 && it.none(Char::isISOControl) }
/** The list's rows while contacts are merged in, found by user: looking through all of them for each contact, an account
 *  with a thousand of them opened slowly (#54). */
internal class FriendRows(friends: List<Friend>) {
    private val all = friends.toMutableList()
    private val at = HashMap<String, Int>().apply { all.forEachIndexed { i, row -> row.user?.let { putIfAbsent(it, i) } } }
    /** Those known by name alone. */
    private val unknown = all.indices.filter { all[it].group == null && all[it].user == null }
    val rows: List<Friend> get() = all

    fun of(user: String): Friend? = at[user]?.let(all::get)
    /** Instead of the row of its user (or row [i]), else at the end. */
    fun put(row: Friend, i: Int? = at[row.user]) {
        if (i != null) all[i] = row else all += row
        row.user?.let { at.putIfAbsent(it, i ?: all.lastIndex) }
    }
    fun merge(contact: YoContact, placeholder: String) {
        val i = at[contact.user] ?: unknown.firstOrNull { all[it].user == null && contact.handles.any { h -> usernameSkeleton(h) == usernameSkeleton(all[it].name) } }
        val old = i?.let(all::get)
        put((old ?: Friend(name = placeholder, color = Repository.nextColor(all), user = contact.user))
            .copy(name = contactName(old?.name, contact.handles.firstOrNull(), contact.name, placeholder), user = contact.user, blocked = contact.blocked, gone = contact.gone, request = !contact.accepted, bot = contact.bot), i)
    }
}
/** Whether [contact] belongs on the list. The core also has contacts of removed friends, not said yes to: on a device
 *  linked later each was a "Yo Request from Yo User". */
internal fun listed(contact: YoContact, friends: List<Friend>, asking: Set<String>): Boolean =
    contact.accepted || contact.blocked || contact.user in asking || friends.any { it.user == contact.user }
/** The name of a group's member for its bar, before their Yo is on it: the list knows only those in a row of their own. */
internal fun strangerNamed(user: String, name: String?, listed: Boolean): ListChange? =
    name?.takeIf { it.isNotBlank() && !listed }?.let { ListChange.SenderNamed(user, it) }
/** Whom something came from for this account itself, so who may be a new request: never a member of a group by a Yo to it. */
internal fun asking(events: List<YoEvent>): Set<String> =
    events.mapNotNull { (it as? YoEvent.Message)?.user ?: (it as? YoEvent.NewChat)?.user }.toSet()
/** Which of the contacts [read] for [events] go on the list, whose [users] are there: a stranger's Yo to a group is the
 *  group's alone. */
internal fun broughtBy(events: List<YoEvent>, read: Collection<YoContact>, users: Set<String>): List<YoContact> {
    val asking = asking(events)
    return read.filter { it.user in users || listed(it, emptyList(), asking) }
}
/** Whether [user] was a friend and is none any more: the account's [storage] does not have them, so another device took
 *  them off (iOS `Friends.take`). Requests are not kept there, a blocked one stays to unblock, and who [arrived] may be in it
 *  only later. An empty storage says nothing: it may not have been read yet. */
internal fun removedElsewhere(user: String?, blocked: Boolean, request: Boolean, storage: Set<String>, arrived: Set<String>): Boolean =
    user != null && !blocked && !request && storage.isNotEmpty() && user !in storage && user !in arrived
/** Whether the storage's [kept] lacks what its bar [row] shows. A name that is there stays: it may be another device's. */
internal fun nameDue(kept: YoFriend, row: Friend, placeholder: String): Boolean =
    row.name != placeholder && !row.request && (kept.name == null && storableName(row.name) != null || kept.color == null)
fun String.hexBytes() = chunked(2).map { it.toInt(16).toByte() }.toByteArray()
fun ByteArray.hex(): String = joinToString("") { "%02x".format(it) }
fun ByteArray.sha256Hex(): String = java.security.MessageDigest.getInstance("SHA-256").digest(this).joinToString("") { "%02x".format(it) }
/** What Devices or, with it closed, the [banner] says of a removal that did not happen: the page has room for what to do. */
internal fun notRemoved(context: Context, failed: YoRemovalFailed, banner: Boolean = false): String {
    val what = context.getString(R.string.md_not_removed, failed.removal.name)
    if (failed.problem == ProductProblem.OPEN_OTHER_DEVICE) {
        return if (banner) "$what: ${context.getString(R.string.md_open_other_device)}"
        else context.getString(R.string.md_not_removed_open_other, failed.removal.name)
    }
    return failed.problem?.let { "$what: ${productProblemText(it, Words)}" } ?: what
}

fun friendlyError(context: Context, error: Exception, removedAsInactive: Boolean = false): String = when (error) {
    is YoException.Network -> context.getString(R.string.ui_yo_can_t_reach_its_server_check_your_connection_and_try_again)
    is YoException.Replaced -> context.getString(if (removedAsInactive) R.string.device_removed_inactive else R.string.device_replaced)
    is YoException.Refused -> when (error.status.toInt()) {
        409 -> context.getString(R.string.ui_that_name_is_taken_try_another)
        429 -> context.getString(R.string.ui_too_many_tries_try_again_later)
        400 -> context.getString(R.string.ui_check_the_name_or_choose_a_longer_one)
        else -> context.getString(R.string.hub_refused,error.status.toInt())
    }
    is YoException.DeviceLimit -> context.getString(deviceLimitText(error.devices.size))
    is YoException.State, is YoException.Closed -> context.getString(R.string.account_unavailable)
    // The core's own words (a save "Busy", an internal step) are for the error log, never the screen.
    is YoException -> { android.util.Log.w("Yo", "core error: ${error::class.simpleName}"); context.getString(R.string.generic_failure) }
    else -> error.message?.takeIf { it.isNotBlank() } ?: context.getString(R.string.generic_failure)
}
