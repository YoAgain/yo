package app.justyo.android

import androidx.core.graphics.withTranslation
import android.content.Context
import android.os.SystemClock
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import uniffi.yo.*
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/** How an item stands: one of these, never two. Times are elapsed ms. */
private sealed interface Stands {
    /** On its way, nothing against it so far. */
    data object Going : Stands
    /** The hub was there but busy or broken, or nothing could be saved, the `tries`-th time in a row; again by itself from
     *  `next` on, until its last try (`Backoff`). 0: tapped after it had [Failed], its bar says so until that try ends. */
    data class Again(val tries: Int, val next: Long) : Stands
    /** Nothing failed: for their new key or their update ([waitOf]), told on the bar; looked at again from `next` on.
     *  Not saved: told again after a restart. */
    data class Waits(val next: Long) : Stands
    /** No connection ([offline]) or the hub's limit (`429`), nothing against it: goes by itself, again from `next` on or
     *  as a network comes ([MediaQueue.connected]), however long it takes; never for a tap. */
    data class Limited(val tries: Int, val next: Long, val offline: Boolean = false) : Stands
    /** The hub refused it for good, or its last try went (`Backoff`): kept until a tap. */
    data object Failed : Stands

    fun due(time: Long) = when (this) { Going -> true; is Again -> next <= time; is Waits -> next <= time; is Limited -> next <= time; Failed -> false }
    /** "Not Sent · Tap to Retry". */
    val missed get() = this is Failed || this is Again && tries == 0
    /** "Waiting to Send": it goes by itself. */
    val later get() = this is Limited || this is Again && tries > 0
}

private data class Outgoing(val id: String, val owner: String, val target: String, val media: YoMedia,
    val video: Boolean, val duration: Int, val held: Boolean = true, val uploaded: Boolean = false,
    val stands: Stands = Stands.Going,
    /** What was picked, when it can go to several chats: the core uploads it once for all of them (`uploadMediaShared`). */
    val share: String? = null,
    /** What its Yo names once uploaded, if not its own [media]: the upload it shares. */
    val via: YoMedia? = null)

/** Which of [due] (a queue's own, in order) begin to upload beside those [under] way (their ids). Not one whose pick is on
 *  its way for another friend: it goes once that is [there] and takes no place meanwhile. Nor the next to a friend whose
 *  first has not left the phone yet ([off]): it could not go before that, and would only take from its line. */
private fun uploadsToBegin(due: List<Outgoing>, under: Set<String>, there: Set<String>, off: Set<String>): List<Outgoing> {
    val behind = mutableSetOf<String>()
    /** Each pick under way, and whether it has left. */
    val picks = due.filter { it.id in under && it.share != null }.associateTo(mutableMapOf()) { it.share to (it.id in off) }
    return due.filter { item ->
        if (item.uploaded || item.target in behind) return@filter false
        val ready = item.share != null && item.share in there
        val left = if (item.id in under) item.id in off || ready else if (ready) null else picks[item.share]
        if (left != null) { if (!left) behind += item.target; return@filter false }
        if (!ready) { behind += item.target; if (item.share != null) picks[item.share] = false }
        true
    }
}
/** What was tapped to go and is still made into what goes (a video converted, a photo made smaller), noted until the queue
 *  has it for good, which takes it under the same [id]. A copy of it as it was lies beside, encrypted under [key]
 *  ([SealedCopy]), all of it there once [whole]. [camera]: a recording of Yo's own. [tries]: the times it was begun. */
internal class Making(val id: String, val owner: String, val target: String, val video: Boolean, val camera: Boolean,
    val share: String?, val key: ByteArray, val whole: Boolean = false, val tries: Int = 0) {
    fun with(whole: Boolean = this.whole, tries: Int = this.tries) = Making(id, owner, target, video, camera, share, key, whole, tries)
}

/**
 * The waits between tries the hub must never see hammered: one blob was put 50 times in a row (Cloudflare, 7.12.).
 * As iOS's `Backoff`: an upload that may go later waits 30 s, doubling to half an hour, one without a connection 5 s,
 * doubling to five minutes; one the hub answered with an error each time waits for a tap after its last try. A received photo's fetch the same, without an end.
 */
internal object Backoff {
    const val UPLOAD_TRIES = 8
    /** Between looks whether their new key was confirmed on another device; confirmed here, it goes at once. */
    const val CONFIRM_MS = 60_000L
    /** The wait (ms) after the `tries`-th failed try. */
    fun waitMs(tries: Int): Long = (30_000L shl (tries - 1).coerceIn(0, 6)).coerceAtMost(1_800_000L)
    /** The same without a connection. A network that comes ends it. [renewed]: it ended with its dead connection, and
     *  there are new ones: at once, twice. */
    fun offlineMs(tries: Int, renewed: Boolean = false): Long =
        if (renewed && tries <= 2) 0 else 5_000L shl (tries - 1).coerceIn(0, 6)
    fun givesUp(tries: Int) = tries >= UPLOAD_TRIES
    /** No connection and the hub's limit (`429`) are no failed try: it waits longer each time as well, never for a tap. */
    fun limitedTries(tries: Int) = (tries + 1).coerceAtMost(UPLOAD_TRIES - 1)
}
data class UndoStack(
    val count: Int, val until: Long, val duration: Long, val video: Boolean = false,
    val kind: ListKind = ListKind.YO, val pausedRemaining: Long? = null,
) {
    fun remaining(now: Long) = pausedRemaining ?: (until - now).coerceAtLeast(0)
    fun fraction(now: Long) = (remaining(now).toFloat() / duration.coerceAtLeast(1)).coerceIn(0f, 1f)
}

/** From here on an upload goes up alone (bytes): a video, or a photo of many details. */
private const val LARGE = 1_000_000L

/** [work] in a place of [own]. Once [silent] it goes on in [spare]'s, if that is free or as it gets free, and its own is the
 *  next one's. */
private suspend fun inPlace(own: Semaphore, spare: Semaphore, silent: Deferred<Unit>, work: suspend () -> Unit) = coroutineScope {
    own.acquire()
    var place = own
    val moves = launch { silent.await(); spare.acquire(); place = spare; own.release() }
    try { work() } finally { withContext(NonCancellable) { moves.cancelAndJoin() }; place.release() }
}

internal data class OutgoingPreview(val id: String, val video: Boolean)

/** All manifests and media are encrypted in the Keystore-backed vault, excluded from Android backup. */
class MediaQueue(
    private val context: Context,
    private val vault: Secrets, private val scope: CoroutineScope, private val now: () -> Session<YoClient>?,
    private val absorb: suspend (YoClient, List<YoEvent>) -> Unit, private val changed: suspend () -> Unit,
) {
    private fun client() = now()?.client
    private fun session() = now()?.id
    private val undoMs=listTimings().undoMs.toLong()
    private val gate = Mutex()
    private val flushGate = Mutex()
    private val flushRequested = AtomicBoolean()
    /** Received photos and videos stored here, to acknowledge at the hub (`MediaAcks`). */
    private val acks = MediaAcks({ vault.read(MediaAcks.NAME) }, { if (it == null) vault.delete(MediaAcks.NAME) else vault.write(MediaAcks.NAME, it) })
    /** A received photo's fetch that failed: its tries and when (elapsed ms) to try again (`Backoff`). Not saved. */
    private val fetchWaits = java.util.concurrent.ConcurrentHashMap<String, Pair<Int, Long>>()
    private var outgoing = listOf<Outgoing>()
    private var incoming = listOf<Received>()
    private var making = listOf<Making>()
    /** Those of [making] this process is at. */
    private val underway = mutableSetOf<String>()
    /** The camera's recordings among them, as long as this process needs them. */
    private val plain = mutableMapOf<String, java.io.File>()
    /** Those the phone had no room for: not made again and again while only a little is free ([roomy]). */
    private val crowded = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    internal var free: () -> Long = { android.os.StatFs(context.noBackupFilesDir.path).availableBytes }
    internal fun roomy() = crowded.isEmpty() || free() >= ROOM
    private val awaited = java.util.concurrent.atomic.AtomicInteger()
    private var loaded = false
    private var generation = 0
    private val releases = mutableMapOf<String, Job>()
    private val paused = mutableSetOf<String>()
    private val yoReleases = mutableMapOf<String, Job>()
    private val mediaStacks = mutableMapOf<String, UndoStack>()
    private val yoStacks = mutableMapOf<String, UndoStack>()
    private val stacks = MutableStateFlow<Map<String, UndoStack>>(emptyMap())
    val undo = stacks.asStateFlow()
    private fun publishStacks() { stacks.value = yoStacks + mediaStacks }
    private val previews=MutableStateFlow<Map<String,List<OutgoingPreview>>>(emptyMap())
    internal val thumbnails=previews.asStateFlow()
    /** What its bar says "Sending" of: under the undo ring or on its way, neither one that waits nor one uploaded behind it. */
    private fun publishPreviews() {
        previews.value = outgoing.groupBy { it.target }.mapValues { (_, items) ->
            val first = items.indexOfFirst { it.stands != Stands.Going }
            items.filterIndexed { at, it -> it.held || it.stands == Stands.Going && (first < 0 || at < first || !it.uploaded) }
                .map { OutgoingPreview(it.id, it.video) }
        }.filterValues { it.isNotEmpty() }
    }
    suspend fun thumbnail(id: String,incoming: Boolean=false): ByteArray? = gate.withLock { vault.read(if(incoming) "in-thumb-$id" else "thumb-$id") }
    var sent: ((String, Boolean, Boolean)->Unit)? = null
    /** A received photo or video is opened: told before it counts as viewed, so its Yo never comes back without it. */
    internal var opened: (suspend (Received) -> Unit)? = null
    var sendYo: (suspend (Friend) -> Unit)? = null
    /** A target with media that did not go (on) or nothing waiting for it any more (off): its bar says so. */
    var unsent: ((String, Boolean) -> Unit)? = null
    /** A photo or video waits ([waitOf]), in the core's outbox or in line here: its bar says for what. */
    var waiting: ((String, ProductText) -> Unit)? = null
    /** The core took one, whatever it waits for there. */
    var queued: ((String) -> Unit)? = null
    /** The newest ones the hub has ([went]). Not saved. */
    private val arrived = ArrayDeque<String>()
    /** A photo or video was dropped, its group has nobody else in it. */
    var groupEmpty: ((String) -> Unit)? = null
    private var unsentTargets = emptySet<String>()
    /** Counts the networks that came ([connected]): a try begun before one and failed after it says nothing of it. */
    @Volatile private var networks = 0
    /** Counts new connections made because those there were dead ([renewed]): a try from before goes again at once on
     *  them, but it counts, so one that never gets through waits longer each time. */
    @Volatile private var renewals = 0
    fun renewed() { renewals++ }
    /** A tap on the bar or the banner: the wait between tries ends now. */
    private val nudge = kotlinx.coroutines.channels.Channel<Unit>(kotlinx.coroutines.channels.Channel.CONFLATED)
    private fun publishUnsent() {
        val now = outgoing.filter { it.stands.missed }.map { it.target }.toSet()
        val before = unsentTargets; unsentTargets = now
        (now - before).forEach { unsent?.invoke(it, true) }
        (before - now).forEach { unsent?.invoke(it, false) }
    }
    suspend fun load() = gate.withLock {
        if (loaded) return@withLock
        // Parse failures propagate. A damaged manifest is never read as an empty queue.
        outgoing = vault.read("outbox")?.let { data -> JSONArray(String(data)).objects().map { j ->
            Outgoing(j.getString("id"), j.getString("owner"), j.getString("target"), mediaFrom(j.getJSONObject("media")),
                j.getBoolean("video"), j.getInt("duration"), j.getBoolean("held"), j.getBoolean("uploaded"),
                if (j.optBoolean("failed")) Stands.Failed else if (j.optBoolean("missed")) Stands.Again(j.optInt("tries"), 0) else Stands.Going,
                j.optString("share").ifEmpty { null }, j.optJSONObject("via")?.let { mediaFrom(it) })
        } }.orEmpty()
        incoming = vault.read("received")?.let { data -> JSONArray(String(data)).objects().map { j ->
            Received(j.getString("id"), j.getString("target"), j.getString("sender"), mediaFrom(j.getJSONObject("media")),
                j.getBoolean("video"), j.getInt("duration"), j.getLong("at"), j.getBoolean("ready"), j.optBoolean("consumed"))
        } }.orEmpty()
        for (held in outgoing.filter { it.held }) { vault.delete("out-${held.id}");vault.delete("thumb-${held.id}") }
        outgoing = outgoing.filter { !it.held }
        for (seen in incoming.filter { it.consumed }) { vault.delete(receivedFile(seen.id));vault.delete("in-thumb-${seen.id}") }
        incoming = incoming.filter { !it.consumed }
        loaded = true
        saveOut(); saveIn(); loadMaking();publishPreviews();publishUnsent()
    }
    /** Where the encrypted copies of [making] lie. */
    internal var folder: () -> java.io.File = { java.io.File(context.noBackupFilesDir, "making") }
    private fun copy(id: String) = java.io.File(folder(), id)
    /** What a start finds: no copy, over already (it goes first, [struck]); no note, nobody's; the queue has it for good, not
     *  made a second time. */
    private fun loadMaking() {
        making = readMaking(vault).filter { item -> copy(item.id).exists() && outgoing.none { it.id == item.id } }
        folder().listFiles().orEmpty().filter { file -> making.none { it.id == file.name } }.forEach { it.delete() }
        saveMaking()
    }
    private fun saveMaking() {
        if (making.isEmpty()) return vault.delete(MAKING)
        vault.write(MAKING, JSONArray(making.map { JSONObject().put("id",it.id).put("owner",it.owner).put("target",it.target).put("video",it.video)
            .put("camera",it.camera).put("share",it.share).put("key",java.util.Base64.getEncoder().encodeToString(it.key))
            .put("whole",it.whole).put("tries",it.tries) }).toString().toByteArray())
    }
    /** The same where a full phone is no reason to stop: said, and it goes on from memory. */
    private fun noteMaking() { try { saveMaking() } catch (e: Exception) { if (!StorageFull.failed(e)) throw e } }
    /** Under [gate]: these are the queue's for good, or nobody wants them any more. The copy first: without it the note is nothing. */
    private fun struck(over: (Making) -> Boolean) {
        val gone = making.filter(over)
        if (gone.isEmpty()) return
        making = making - gone.toSet()
        gone.forEach { copy(it.id).delete(); plain.remove(it.id)?.delete(); crowded -= it.id }
        noteMaking()
    }
    /** Tapped: from here on it goes, also if Yo is left or ended before it is made ([make], [remake]). [recording]: the camera's
     *  file, this queue's from here on. A phone too full for the copy says so at once, and it goes on from what is there. */
    internal suspend fun begin(c: YoClient, target: String, video: Boolean, share: String?, recording: java.io.File? = null, open: () -> java.io.InputStream): String {
        load()
        val item = Making(UUID.randomUUID().toString(), c.userId(), target, video, recording != null, share, randomBytes(SealedCopy.KEY))
        gate.withLock {
            check(c === client())
            making = making + item; underway += item.id
            recording?.let { plain[item.id] = it }
            try { folder().mkdirs(); copy(item.id).createNewFile(); saveMaking() } catch (e: Exception) {
                if (!StorageFull.failed(e)) { underway -= item.id; struck { it.id == item.id }; throw e }
            }
        }
        val whole = try { open().use { SealedCopy.write(it, copy(item.id), item.key) }; true }
            // One that cannot be read says so as it is made.
            catch (e: Exception) { if (StorageFull.failed(e)) crowded += item.id; false }
        gate.withLock {
            // Signed out meanwhile, or its group left.
            if (making.none { it.id == item.id }) { copy(item.id).delete(); crowded -= item.id }
            else if (whole) { making = making.map { if (it.id == item.id) it.with(whole = true) else it }; noteMaking() }
            // Its beginning helps nobody, and takes room.
            else runCatching { java.io.FileOutputStream(copy(item.id)).close() }
        }
        return item.id
    }
    /** Makes the one of [begin] and queues it. In [front] one that fails is said and over; behind it stays for another try, as
     *  Android may take the encoder from an app nobody sees; on a full phone until there is room. */
    internal suspend fun make(c: YoClient, id: String, held: Boolean, front: () -> Boolean, convert: suspend (Making) -> PreparedMedia) {
        try {
            val item = gate.withLock {
                val item = making.firstOrNull { it.id == id } ?: return
                // Counted before: one that ends Yo itself is not tried for ever.
                item.with(tries = item.tries + 1).also { next -> making = making.map { if (it.id == id) next else it }; noteMaking() }
            }
            try {
                if (item.tries > MAKE_TRIES + 2) error(context.getString(if (item.video) R.string.video_not_prepared else R.string.ui_couldn_t_open_this_photo_or_video))
                val ready = convert(item)
                stage(c, item.target, ready.bytes, ready.width, ready.height, ready.video, ready.duration, held, item.share, made = id)
                // The copy does from here on.
                gate.withLock { if (making.any { it.id == id && it.whole }) plain.remove(id)?.delete() }
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                // Signed out meanwhile, or its group left: its files went under it, and nobody is to hear of that.
                if (gate.withLock { making.none { it.id == id } }) return
                if (StorageFull.failed(e)) {
                    gate.withLock {
                        crowded += id
                        making = making.map { if (it.id == id) it.with(tries = item.tries - 1) else it }
                    }
                    throw e
                }
                if (!front()) return
                gate.withLock { struck { it.id == id } }
                throw e
            }
        } finally { letGo(listOf(id)) }
    }
    /** This process is not at them any more; what the queue has not taken is made anew ([remake]). */
    internal suspend fun letGo(ids: List<String>) = kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
        gate.withLock { underway -= ids.toSet() }; Unit
    }
    /** Called off, or said that they do not go; those the queue took are not here any more. */
    internal suspend fun giveUp(ids: List<String>) = kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
        gate.withLock { underway -= ids.toSet(); struck { it.id in ids } }
    }
    /** What to make it of: the recording while there is one, else the copy, decrypted into [temporary]. */
    internal suspend fun source(item: Making, temporary: java.io.File): java.io.File {
        gate.withLock { plain[item.id] }?.takeIf { it.exists() }?.let { return it }
        check(item.whole) { context.getString(R.string.ui_couldn_t_open_this_photo_or_video) }
        SealedCopy.read(copy(item.id), temporary, item.key)
        return temporary
    }
    /** What an earlier Yo began and did not finish. No undo ring: its time ran out with that one. */
    internal suspend fun remake(front: () -> Boolean, convert: suspend (Making) -> PreparedMedia) {
        load()
        val c = client() ?: return
        val had = mutableSetOf<String>()
        var failure: Exception? = null
        while (true) {
            val next = gate.withLock {
                making.firstOrNull { it.id !in had && it.id !in underway && (it.id !in crowded || roomy()) && unmade(it, c.userId()) && (front() || behind(it)) }
                    ?.also { underway += it.id }
            } ?: break
            had += next.id
            try { make(c, next.id, held = false, front, convert) } catch (e: CancellationException) { throw e }
            catch (e: Exception) { failure = failure ?: e }
        }
        failure?.let { throw it }
    }
    /** Tried again with Yo not in front. */
    private fun behind(item: Making) = item.tries < MAKE_TRIES && (item.whole || item.id in plain)
    /** Under [gate]: [owner]'s, and the queue does not have it. */
    private fun unmade(item: Making, owner: String) = item.owner == owner && outgoing.none { it.id == item.id }
    /** While [work] makes something for a friend chosen already, Yo goes on once left. */
    fun awaits(work: Job) { awaited.incrementAndGet(); work.invokeOnCompletion { awaited.decrementAndGet() } }
    private fun saveOut() {
        check(loaded)
        vault.write("outbox", JSONArray(outgoing.map { item -> JSONObject().put("id",item.id).put("owner",item.owner)
            .put("target",item.target).put("media",mediaJson(item.media)).put("video",item.video).put("duration",item.duration)
            .put("held",item.held).put("uploaded",item.uploaded).put("missed",item.stands is Stands.Again || item.stands == Stands.Failed)
            .put("failed",item.stands == Stands.Failed).put("tries",(item.stands as? Stands.Again)?.tries ?: 0)
            .put("share",item.share).put("via",item.via?.let { mediaJson(it) }) }).toString().toByteArray())
    }
    private fun saveIn() {
        check(loaded)
        vault.write("received", JSONArray(incoming.map { item -> JSONObject().put("id",item.id).put("target",item.target)
            .put("sender",item.sender).put("media",mediaJson(item.media)).put("video",item.video).put("duration",item.duration)
            .put("at",item.at).put("ready",item.ready).put("consumed",item.consumed) }).toString().toByteArray())
    }
    /** A photo or video written: a full phone says so (once), and the hint goes when one is written again. */
    private fun keep(name: String, bytes: ByteArray) {
        try { vault.write(name, bytes) } catch (e: Exception) { StorageFull.failed(e); throw e }
        StorageFull.written()
    }
    /** [c]: the account's client it was made for; never queued for another one. [share] names what was picked, if it can go
     *  to several chats. */
    suspend fun stage(c: YoClient, target: String, bytes: ByteArray, width: Int, height: Int, video: Boolean = false, duration: Int = 0, held: Boolean = true, share: String? = null,
        made: String? = null): String {
        load()
        check(c === client())
        val version = generation
        val sealed = sealMedia(bytes, width.toUShort(), height.toUShort())
        val thumbnail=mediaThumbnail(bytes,video)
        val item = Outgoing(made ?: UUID.randomUUID().toString(), c.userId(), target, sealed.media, video, duration, held, share = share)
        gate.withLock {
            check(c === client() && version == generation)
            // Undone, or its group left, while it was made.
            if (made != null && making.none { it.id == made }) return item.id
            keep("out-${item.id}", sealed.ciphertext)
            val before = outgoing
            outgoing = (if (held) outgoing else again(target)) + item
            if(thumbnail!=null) vault.write("thumb-${item.id}",thumbnail)
            try { saveOut();publishPreviews() } catch (e: Exception) { outgoing = before; vault.delete("out-${item.id}");vault.delete("thumb-${item.id}");throw e }
            if (!held) struck { it.id == made }
            if (held) {
                val items = outgoing.filter { it.target == target && it.held }
                val stack = UndoStack(items.size, SystemClock.elapsedRealtime() + undoMs, undoMs,
                    video, if (video) ListKind.VIDEO else ListKind.PHOTO, undoMs.takeIf { target in paused })
                mediaStacks[target] = stack
                publishStacks()
                scheduleRelease(target, stack)
            }
        }
        nudge.trySend(Unit); wake()
        return item.id
    }
    private fun scheduleRelease(target: String, stack: UndoStack) {
        releases.remove(target)?.cancel()
        if (stack.pausedRemaining != null) return
        releases[target] = scope.launch(Dispatchers.IO) {
            delay(stack.remaining(SystemClock.elapsedRealtime()))
            gate.withLock {
                if (mediaStacks[target] !== stack) return@launch
                val before = outgoing
                outgoing = again(target).map { if (it.target == target) it.copy(held = false) else it }
                try { saveOut() } catch (e: Exception) { outgoing = before; throw e }
                // Until here Yo ended under the undo ring makes it anew.
                struck { item -> outgoing.any { it.id == item.id && !it.held } }
                releases.remove(target)
                mediaStacks.remove(target)
                publishStacks()
            }
            nudge.trySend(Unit); wake()
        }
    }

    suspend fun pause(target: String, expectedSession: Long) = gate.withLock {
        if (session() != expectedSession) return@withLock
        paused.add(target)
        val stack = mediaStacks[target] ?: return@withLock
        val remaining = stack.remaining(SystemClock.elapsedRealtime())
        val waiting = stack.copy(pausedRemaining = remaining)
        mediaStacks[target] = waiting
        publishStacks()
        scheduleRelease(target, waiting)
    }

    suspend fun resume(target: String, expectedSession: Long) = gate.withLock {
        if (session() != expectedSession || !paused.remove(target)) return@withLock
        val stack = mediaStacks[target] ?: return@withLock
        val remaining = stack.pausedRemaining ?: return@withLock
        val waiting = stack.copy(until = SystemClock.elapsedRealtime() + remaining, pausedRemaining = null)
        mediaStacks[target] = waiting
        publishStacks()
        scheduleRelease(target, waiting)
    }

    /** Something for `target` is under its undo ring or on its way. */
    suspend fun waits(target: String) = gate.withLock { waitsFor(target, yoStacks + mediaStacks, outgoing.filter { it.stands != Stands.Failed }.map { it.target }) }
    suspend fun isWaiting(id: String) = gate.withLock { outgoing.any { it.id == id } }
    /** How a staged one ended: the hub has it, or not (it was dropped, or it waits for someone, or behind one that does);
     *  null: still on its way. */
    suspend fun went(id: String): Boolean? = gate.withLock {
        val item = outgoing.firstOrNull { it.id == id } ?: return@withLock id in arrived
        val upTo = outgoing.filter { it.target == item.target && it.owner == item.owner }.takeWhile { it.id != id } + item
        if (upTo.any { it.stands is Stands.Waits || it.stands.later || it.stands == Stands.Failed }) false else null
    }
    /** Under [gate]: what waits for `target`'s key asks again now, and says so again: something new goes there. */
    private fun again(target: String) = outgoing.map { if (it.stands is Stands.Waits && it.target == target) it.copy(stands = Stands.Going) else it }
    /** The bytes that left the phone (Android's count for this app), not those handed over: on a slow line they wait in its
     *  buffer. Another upload's count too: then the next only begins sooner. Not to be had, it fails no photo: they go one
     *  after the other. */
    internal var left: () -> Long = { runCatching { android.net.TrafficStats.getUidTxBytes(android.os.Process.myUid()) }.getOrDefault(0) }
    /** Picks ([Outgoing.share]) this process brought to the hub: the other friends' need no upload any more. */
    private val picksThere = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    /** Whether the queue has something to do by itself for `owner`: an upload, or a target's first in line. What waits
     *  for someone or for a tap keeps nothing awake, nor does what is behind it. */
    private fun busy(items: List<Outgoing>, owner: String, time: Long): Boolean {
        fun goes(item: Outgoing) = item.stands is Stands.Going || item.stands is Stands.Again || item.stands is Stands.Limited || item.stands.due(time)
        val own = items.filter { it.owner == owner }
        return own.any { !it.uploaded && goes(it) } || own.distinctBy { it.target }.any(::goes)
    }
    /** Whether something is under its undo ring, on its way or to be tried again. */
    suspend fun goesOn(): Boolean { load(); return gate.withLock { yoStacks.isNotEmpty() || awaited.get() > 0 || client()?.userId()?.let { user ->
        making.any { unmade(it, user) && (it.id in underway || behind(it)) } || outgoing.any { it.owner == user && rings(it) } || busy(outgoing, user, SystemClock.elapsedRealtime()) } ?: false } }
    /** Under its undo ring, which runs out by itself. */
    private fun rings(item: Outgoing) = item.held && item.target !in paused
    /** Photos and videos not with the core yet, but those that wait for someone else's key or update, and what is behind them. */
    suspend fun unsentIds(): Set<String> {
        load()
        return gate.withLock {
            val own = client()?.userId()?.let { user -> outgoing.filter { it.owner == user } }.orEmpty()
            val others = own.filter { it.stands is Stands.Waits }.map { it.target }.toSet()
            val unmade = client()?.userId()?.let { user -> making.filter { unmade(it, user) } }.orEmpty()
            (own.filter { it.target !in others }.map { it.id } + unmade.map { it.id }).toSet()
        }
    }
    /** All of them of [owner], whatever they wait for. */
    suspend fun unsentOf(owner: String): Int { load(); return gate.withLock { outgoing.count { it.owner == owner } + making.count { unmade(it, owner) } } }
    /** An upload is on its way now. */
    @Volatile var uploads = false
        private set
    /** For the worker of a Yo that was left: until all that can go now went or met something. */
    suspend fun settled() {
        // It runs with a network: what met none goes now.
        connected(); wake()
        while (gate.withLock {
            val now = SystemClock.elapsedRealtime(); val own = client()?.userId()?.let { user -> outgoing.filter { it.owner == user } }.orEmpty()
            fun goes(item: Outgoing) = rings(item) || !item.held && item.stands !is Stands.Waits && item.stands != Stands.Failed && item.stands.due(now)
            yoStacks.isNotEmpty() || awaited.get() > 0 || making.any { it.id in underway } || own.any { !it.uploaded && goes(it) } || own.distinctBy { it.target }.any(::goes)
        }) delay(500)
    }
    suspend fun holdYo(friend: Friend) = gate.withLock {
        val target = friend.target
        val count = (yoStacks[target]?.count ?: 0) + 1
        val duration = friend.undoSeconds * 1000L
        val stack = UndoStack(count, SystemClock.elapsedRealtime() + duration, duration)
        yoStacks[target] = stack
        publishStacks()
        yoReleases.remove(target)?.cancel()
        yoReleases[target] = scope.launch(Dispatchers.IO) {
            delay(duration)
            gate.withLock {
                if (yoStacks[target] !== stack) return@launch
                yoStacks.remove(target)
                yoReleases.remove(target)
                publishStacks()
            }
            repeat(count) { sendYo?.invoke(friend.copy(undo = false)) }
        }
    }

    suspend fun cancel(target: String) = gate.withLock {
        val removed = outgoing.filter { it.target == target && it.held }
        if (removed.isNotEmpty()) {
            struck { item -> removed.any { it.id == item.id } }
            val before = outgoing
            outgoing = outgoing.filterNot { it.target == target && it.held }
            try { saveOut() } catch (e: Exception) { outgoing = before; throw e }
            removed.forEach { vault.delete("out-${it.id}"); vault.delete("thumb-${it.id}") }
            publishPreviews()
        }
        releases.remove(target)?.cancel()
        yoReleases.remove(target)?.cancel()
        mediaStacks.remove(target)
        yoStacks.remove(target)
        publishStacks()
    }
    /** What waits for these targets goes, also under the undo ring: groups this account is out of. */
    suspend fun drop(targets: Set<String>) {
        if (targets.isEmpty()) return
        load()
        gate.withLock {
            struck { it.target in targets }
            dropItems { it.target in targets }
            targets.forEach { releases.remove(it)?.cancel(); yoReleases.remove(it)?.cancel(); mediaStacks.remove(it); yoStacks.remove(it) }
            publishStacks()
        }
    }
    /** Under [gate]. */
    private fun dropItems(over: (Outgoing) -> Boolean) {
        val gone = outgoing.filter(over)
        if (gone.isEmpty()) return
        val before = outgoing
        outgoing = outgoing.filterNot(over)
        try { saveOut() } catch (e: Exception) { outgoing = before; throw e }
        gone.forEach { vault.delete("out-${it.id}"); vault.delete("thumb-${it.id}") }
        publishPreviews(); publishUnsent()
    }
    /** What did not go to `target` (all, without one) is tried again now, also what the hub refused before or what waited
     *  for their new key. */
    suspend fun retry(target: String? = null) {
        load()
        gate.withLock {
            val waiting = { o: Outgoing -> o.stands != Stands.Going && (target == null || o.target == target) }
            if (outgoing.none(waiting)) return@withLock
            // Its bar says "Not Sent" until it went.
            outgoing = outgoing.map { if (waiting(it)) it.copy(stands = if (it.stands.missed) Stands.Again(0, 0) else Stands.Going) else it }
            saveOut(); publishPreviews()
        }
        nudge.trySend(Unit); wake()
    }
    /** `target`'s key was confirmed: its own go, and all that waits is looked at, a group may have waited for them too.
     *  What waits for someone else still does, told once. */
    suspend fun confirmed(target: String) {
        load()
        gate.withLock { outgoing = outgoing.map { if (it.stands is Stands.Waits) it.copy(stands = Stands.Waits(0)) else it } }
        retry(target)
        nudge.trySend(Unit); wake()
    }
    /** A network came, or Yo is back in front (one may have come unheard): what met none goes now, not after its wait.
     *  [sure]: false when only the hub answered something again; then its waits go on growing, so one that never gets
     *  through is not sent over and over. */
    suspend fun connected(sure: Boolean = true) {
        load()
        val offline = { o: Outgoing -> (o.stands as? Stands.Limited)?.let { it.offline && (sure || it.tries < Backoff.UPLOAD_TRIES - 1) } == true }
        gate.withLock {
            if (sure) networks++
            if (outgoing.none(offline)) return
            outgoing = outgoing.map {
                if (offline(it)) (it.stands as Stands.Limited).let { s -> it.copy(stands = s.copy(tries = if (sure) 0 else s.tries, next = 0)) } else it
            }
        }
        nudge.trySend(Unit); wake()
    }
    /** A try that failed: kept on disk in any case. One that may go later is tried again with backoff, its bar says "Waiting
     *  to Send": without a connection or past the hub's limit for as long as it takes, with a hub that only answers errors
     *  up to its last try. That one, and one the hub refused, waits for a tap: "Not Sent · Tap to Retry". The banner says
     *  why. One whose key is to be confirmed first did not fail: it keeps its place. With the session it [began] in over,
     *  nothing. [network], [renewal]: `networks` and `renewals` as the try began. */
    private suspend fun missed(item: Outgoing, error: Exception, version: Int, began: Session<YoClient>, network: Int, renewal: Int) {
        val c = began.client
        // It waited here until the upload it shares was closed (at the core, nothing queued): one of its own, at once. The
        // person hears nothing of it.
        if (error is YoException.MediaClosed) {
            gate.withLock {
                if (version != generation) return
                outgoing = outgoing.map { if (it.id == item.id) it.copy(media = mediaAgain(it.media), share = null, via = null, uploaded = false) else it }
                saveOut(); publishPreviews()
            }
            nudge.trySend(Unit)
            return
        }
        // Its group is over (nobody else in it, or this account out of it): it can never go.
        if (groupMediaOver(error, item.target) {
                runCatching { c.groups() }.getOrNull()?.firstOrNull { "group:${it.id}" == item.target }?.left == true
            }) {
            gate.withLock { if (version == generation) dropItems { it.id == item.id } }
            if (error is YoException.GroupEmpty && session() == began.id) groupEmpty?.invoke(item.target)
            return
        }
        val problem = Problems.problemOf(error)
        mediaWaitOf(error)?.let waits@{ wait ->
            val later = wait.text == ProductText.WAITING_TO_SEND
            val told = gate.withLock {
                val latest = outgoing.firstOrNull { it.id == item.id }
                if (version != generation || session() != began.id || latest == null) return
                // Its connection was of the network before: it is still due, and goes again at once on the new one.
                if (problem == ProductProblem.NO_CONNECTION && network != networks) { nudge.trySend(Unit); return }
                val now = SystemClock.elapsedRealtime()
                val stands: Stands = when {
                    !later -> Stands.Waits(now + Backoff.CONFIRM_MS)
                    problem == ProductProblem.NO_CONNECTION || problem == ProductProblem.TOO_MANY_TRIES ->
                        Backoff.limitedTries((latest.stands as? Stands.Limited)?.tries ?: 0).let {
                            val offline = problem == ProductProblem.NO_CONNECTION
                            val wait = if (offline) Backoff.offlineMs(it, renewed = renewal != renewals) else Backoff.waitMs(it)
                            if (wait == 0L) nudge.trySend(Unit)
                            Stands.Limited(it, now + wait, offline)
                        }
                    else -> (((latest.stands as? Stands.Again)?.tries ?: 0) + 1).let {
                        if (Backoff.givesUp(it)) return@waits
                        Stands.Again(it, now + Backoff.waitMs(it))
                    }
                }
                outgoing = outgoing.map { if (it.id != item.id) it else it.copy(stands = stands) }
                saveOut(); publishPreviews(); publishUnsent()
                // Here, as below.
                // Without a network the banner says what the bar does, as for a Yo.
                if (later) Problems.report(if (problem == ProductProblem.NO_CONNECTION) ProductProblem.WAITING else problem) { scope.launch { retry() } }
                // One found at the start (its `next` 0) was told only before that: again.
                if (later) latest.stands.later && (latest.stands as? Stands.Again)?.next != 0L else latest.stands is Stands.Waits
            }
            if (!told) waiting?.invoke(item.target, wait.text)
            return
        }
        gate.withLock {
            if (version != generation || session() != began.id) return
            outgoing = outgoing.map { if (it.id != item.id) it else it.copy(stands = Stands.Failed) }
            saveOut(); publishPreviews(); publishUnsent()
            // Here, not after: a sign-out's `clear` waits for the gate, and the banner's own clear follows it.
            Problems.report(if (problem == ProductProblem.FAILED) ProductProblem.NOT_SENT else problem) { scope.launch { retry() } }
        }
    }
    fun wake() {
        if (!flushRequested.compareAndSet(false, true)) return
        scope.launch(Dispatchers.IO) {
            flushGate.lock()
            // Those on their way up. Each tells the loop as it ends: its message waits for no other's.
            val uploading = java.util.concurrent.ConcurrentHashMap<String, UploadRace>()
            // One large one at a time: halves of three help nobody on a slow line. Small ones go beside it.
            val large = Semaphore(1); val small = Semaphore(2)
            // For one that hangs. A single one: where nothing gets through they are not all begun, each in memory.
            val spare = Semaphore(1)
            // One whose pick is at the hub already: nothing is uploaded, so it waits for no upload.
            val there = Semaphore(1)
            // Those that have left the phone: only their answer is still to come.
            val off = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
            try { coroutineScope { try {
                flushRequested.set(false)
                load()
                val version = generation
                var pause = 1000L
                suspend fun beginUploads(began: Session<YoClient>) {
                    val c = began.client; val now = SystemClock.elapsedRealtime()
                    // Before the queue: one that ends in between is still under way here or uploaded there, never neither,
                    // and began again. Its end looks once more (`nudge`).
                    val under = HashSet(uploading.keys)  // not toSet(): it throws where the only one ends meanwhile
                    for (item in uploadsToBegin(gate.withLock { outgoing }.filter { it.owner == c.userId() && it.stands.due(now) }, under, picksThere, off)) {
                        val race = UploadRace(again = {
                            val received = c.uploadMediaShared(sendTarget(item.target), "${item.id}/2", item.media, checkNotNull(vault.read("out-${item.id}"))).events
                            if (received.isNotEmpty()) scope.launch { absorb(c, received) }
                        })
                        uploading[item.id] = race; uploads = true
                        launch(Dispatchers.IO) {
                            try { inPlace(if (item.share?.let { it in picksThere } == true) there else if (item.media.size.toLong() >= LARGE) large else small, spare, race.silent) {
                                if(c !== client() || version != generation || race.stopped) return@inPlace
                                val network = networks; val renewal = renewals
                                try {
                                    val data=gate.withLock { if(version == generation) vault.read("out-${item.id}") else null } ?: return@inPlace
                                    // Also one for a single friend goes as a pick (its id): how many fetches it is for is named once its Yo
                                    // is there. A new device of theirs is only heard of then, and would find an upload for those known before gone.
                                    // The second try beside it is a pick of its own ([again]): if that one is there first, its Yo names [media].
                                    var shared: uniffi.yo.SharedUpload? = null
                                    val before = left()
                                    val leaves = launch {
                                        while (left() - before < item.media.size.toLong()) delay(50)
                                        off += item.id; nudge.trySend(Unit)
                                    }
                                    try { race.run {
                                        shared = c.uploadMediaShared(sendTarget(item.target), item.share ?: item.id, item.media, data)
                                    } } finally { leaves.cancel() }
                                    absorb(c, shared?.events.orEmpty())
                                    // Only what the hub has as this pick's: not a second try's own.
                                    if (shared != null && version == generation) item.share?.let { picksThere += it }
                                    gate.withLock {
                                        if(c === client() && version == generation) {
                                            outgoing=outgoing.map { if(it.id==item.id) it.copy(uploaded=true, via=shared?.media, stands=if(it.stands.missed) Stands.Again(0, 0) else Stands.Going) else it }; saveOut(); publishPreviews()
                                        }
                                    }
                                } catch(e: CancellationException) { throw e } catch(e: Exception) {
                                    // Given up here, nothing failed.
                                    if (!race.stopped) missed(item, e, version, began, network, renewal)
                                }
                            } } finally { uploading.remove(item.id); off.remove(item.id); uploads = uploading.isNotEmpty(); nudge.trySend(Unit) }
                        }
                    }
                }
                while (isActive && version == generation) {
                    val began = now() ?: break
                    val c = began.client
                    // One refused for good waits for a tap; it holds back what came after it to the same target.
                    val items = gate.withLock { outgoing }
                    val pending = gate.withLock { incoming.filter { !it.ready && !it.consumed } }
                    val now = SystemClock.elapsedRealtime()
                    if (!busy(items, c.userId(), now) && pending.isEmpty() && !acks.pending()) break
                    var progress = false
                    uploading.forEach { (id, race) -> if (items.none { it.id == id }) race.stop() }
                    // Upload independently, but emit messages below in manifest/target order.
                    beginUploads(began)
                    val blockedTargets = mutableSetOf<String>()
                    for (item in items) {
                        if (item.target in blockedTargets || c !== client() || generation != version) continue
                        val network = networks; val renewal = renewals
                        try {
                            if (item.owner != c.userId()) continue
                            // What an upload that ended meanwhile lets go begins now, not after all these Yos.
                            beginUploads(began)
                            val latest = gate.withLock { outgoing.firstOrNull { it.id == item.id } }
                            if (latest == null || latest.held || !latest.uploaded || !latest.stands.due(now)) { blockedTargets += item.target; continue }
                            val media = latest.via ?: latest.media
                            sendOnce(send = {
                                try {
                                    c.send(sendTarget(item.target),
                                        if (item.video) MessageKind.Video(media, item.duration.toUInt()) else MessageKind.Photo(media)) to null
                                } catch (e: YoException) { emptyList<YoEvent>() to (waitOf(e)?.takeIf { it.queued } ?: throw e) }
                            }, failed = { throw it }, went = { (events, wait) ->
                                progress = true
                                // In the outbox only: not gone, no "Yo 📷" for who shared it.
                                val gone = wait == null && c.sendWaits(sendTarget(item.target)) == null
                                val last = gate.withLock {
                                    if (generation != version) return@withLock null
                                    outgoing = outgoing.filterNot { it.id == item.id }
                                    if (gone) { arrived += item.id; if (arrived.size > 100) arrived.removeFirst() }
                                    publishPreviews(); publishUnsent()
                                    if (outgoing.none { it.stands.later }) Problems.resolve(ProductProblem.WAITING)
                                    outgoing.none { it.target == item.target }
                                }
                                if (last != null && c === client()) {
                                    queued?.invoke(item.target)
                                    if (wait != null) waiting?.invoke(item.target, wait.text) else sent?.invoke(item.target, last, item.video)
                                }
                                // Its files first: on a full phone the shorter list then has room.
                                gate.withLock {
                                    if (generation != version) return@withLock
                                    vault.delete("out-${item.id}")
                                    vault.delete("thumb-${item.id}")
                                    saveOut()
                                }
                                absorb(c, events)
                            }, after = { e -> if (!StorageFull.failed(e)) android.util.Log.w("YoMedia", "after a send", e) })
                        } catch (e: CancellationException) { throw e }
                        catch (e: Exception) { blockedTargets += item.target; missed(item, e, version, began, network, renewal) }
                    }
                    for (item in pending) {
                        if (c !== client() || version != generation) break
                        if ((fetchWaits[item.id]?.second ?: 0L) > now) continue
                        try {
                            val bytes = c.fetchMedia(item.media)
                            if (c !== client() || version != generation) break
                            if (bytes != null) {
                                val thumbnail=runCatching { mediaThumbnail(bytes,item.video) }.getOrNull()
                                gate.withLock {
                                    if(c !== client() || version != generation) return@withLock
                                    keepReceived({ keep(receivedFile(item.id),bytes) },
                                        thumbnail?.let { { vault.write("in-thumb-${item.id}",it) } }) { StorageFull.failed(it) }
                                    // Stored: its fetch is to be acknowledged at the hub (never before; `MediaAcks`),
                                    // noted before it counts as ready: cut off in between, it is fetched and noted again.
                                    acks.add(item.media.id.hex())
                                    incoming = incoming.map { if (it.id == item.id) it.copy(ready=true) else it }; saveIn()
                                }
                            } else gate.withLock { incoming = incoming.filter { it.id != item.id }; saveIn() }
                            fetchWaits.remove(item.id)
                            downloadChanges.update { it + 1 }; progress = true; changed()
                        } catch (e: CancellationException) { throw e } catch (e: Exception) {
                            android.util.Log.w("YoMedia", "fetch failed", e)
                            StorageFull.failed(e)
                            val tries = (fetchWaits[item.id]?.first ?: 0) + 1
                            fetchWaits[item.id] = tries to SystemClock.elapsedRealtime() + Backoff.waitMs(tries)
                        }
                    }
                    // Each request only while this account's client is still the one (signed out meanwhile: stops).
                    if (acks.send(SystemClock.elapsedRealtime(), { c === client() && version == generation }) { c.ackMedia(it.hexBytes()) }) progress = true
                    if (progress) pause=1000 else pause=(pause*2).coerceAtMost(30000)
                    if (withTimeoutOrNull(pause) { nudge.receive() } != null) pause=1000
                }
            } finally { uploading.values.forEach { it.stop() } } } } finally { flushGate.unlock() }
        }
    }
    suspend fun expect(id: String, target: String, sender: String, kind: MessageKind, at: Long) {
        val m = when(kind) { is MessageKind.Photo -> kind.media; is MessageKind.Video -> kind.media; else -> return }
        load()
        gate.withLock {
            if (incoming.any { it.id == id }) return@withLock
            val item=Received(id,target,sender,m,kind is MessageKind.Video,(kind as? MessageKind.Video)?.durationMs?.toInt() ?: 0,at)
            val before=incoming; incoming=incoming+item
            try { saveIn() } catch(e: Exception) { incoming=before; throw e }
        }
        changed(); nudge.trySend(Unit)
    }
    suspend fun received() = gate.withLock { incoming.filter { !it.consumed }.sortedBy { it.at } }
    private val downloadChanges = MutableStateFlow(0L)
    /** Its file, whole. It counts as seen only once it shows ([seen]). */
    suspend fun open(item: Received): ByteArray {
        downloadChanges.first {
            gate.withLock { incoming.firstOrNull { it.id == item.id }?.ready != false }
        }
        return gate.withLock { vault.read(receivedFile(item.id)) } ?: error(context.getString(R.string.photo_unavailable))
    }
    /** It shows, a video: it plays. Never again after this, even if Yo ends before the viewer closes. */
    suspend fun seen(item: Received) {
        opened?.invoke(item)
        gate.withLock {
            val before = incoming
            incoming = incoming.map { if (it.id == item.id) it.copy(consumed = true) else it }
            try { saveIn() } catch (e: Exception) { incoming = before; throw e }
        }
    }
    suspend fun forget(items: List<Received>) {
        gate.withLock {
            items.forEach { vault.delete(receivedFile(it.id));vault.delete("in-thumb-${it.id}") }
            incoming=incoming.filter { item -> items.none { it.id==item.id } }; saveIn()
        }
        changed()
    }
    suspend fun clear() = gate.withLock {
        generation++
        releases.values.forEach { it.cancel() }; releases.clear(); paused.clear()
        yoReleases.values.forEach { it.cancel() }; yoReleases.clear()
        mediaStacks.clear(); yoStacks.clear()
        outgoing=emptyList(); picksThere.clear(); incoming=emptyList(); loaded=false; stacks.value=emptyMap();previews.value=emptyMap(); downloadChanges.update { it + 1 }
        unsentTargets=emptySet()
        making=emptyList(); underway.clear(); folder().deleteRecursively(); crowded.clear(); plain.values.forEach { it.delete() }; plain.clear()
    }
    suspend fun stageCard(context: Context, c: YoClient, target: String, text: String,users: List<String>,groups: List<String>): String {
        val bitmap=androidx.core.graphics.createBitmap(1080,1080)
        val canvas=Canvas(bitmap); canvas.drawColor(Color.rgb(155,89,182))
        val typeface=androidx.core.content.res.ResourcesCompat.getFont(context,R.font.montserrat_bold) ?: Typeface.DEFAULT_BOLD
        val heading=Paint(Paint.ANTI_ALIAS_FLAG).apply { color=Color.WHITE;textAlign=Paint.Align.CENTER;textSize=96f;this.typeface=typeface }
        canvas.drawText("Yo",540f,70f-heading.fontMetrics.ascent,heading)
        val sentence=android.text.SpannableString(text)
        fun mark(value: String,span: ()->Any) {
            if(value.isEmpty()) return
            var from=0
            while(true) { val start=text.indexOf(value,from);if(start<0) break;sentence.setSpan(span(),start,start+value.length,android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);from=start+value.length }
        }
        users.distinct().forEach { mark(it) { android.text.style.ForegroundColorSpan(Color.rgb(241,196,15)) } }
        groups.distinct().forEach { mark(it) { android.text.style.UnderlineSpan() } }
        val paint=android.text.TextPaint(Paint.ANTI_ALIAS_FLAG).apply { color=Color.WHITE;textSize=116f;this.typeface=typeface }
        fun layout()=android.text.StaticLayout.Builder.obtain(sentence,0,sentence.length,paint,900)
            .setAlignment(android.text.Layout.Alignment.ALIGN_CENTER).setIncludePad(false).build()
        var layout=layout()
        while((layout.lineCount>5 || layout.height>790) && paint.textSize>35f) { paint.textSize=(paint.textSize*.9f).coerceAtLeast(35f);layout=layout() }
        canvas.withTranslation(90f,200f+(790f-layout.height)/2) { layout.draw(this) }
        val bytes=ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.JPEG,90,it) }.toByteArray(); bitmap.recycle()
        return stage(c,target,bytes,1080,1080,held=false)
    }
    companion object {
        private const val MAKING = "making"
        /** So often one is begun with Yo not in front. */
        internal const val MAKE_TRIES = 3
        /** The copy, the file as it is made and the queue's own. */
        private val ROOM = 3 * LargestVideo
        internal fun readMaking(vault: Secrets) = vault.read(MAKING)?.let { data -> JSONArray(String(data)).objects().map { j ->
            Making(j.getString("id"), j.getString("owner"), j.getString("target"), j.getBoolean("video"), j.getBoolean("camera"),
                j.optString("share").ifEmpty { null }, java.util.Base64.getDecoder().decode(j.getString("key")), j.getBoolean("whole"), j.getInt("tries"))
        } }.orEmpty()
        /** What a bar's sign opens: only media downloaded, checked and written whole (`ready`), oldest first. One
         *  still loading stays on its bar, loading; the viewer never waits for a file or takes one in while open. */
        fun openable(media: List<Received>, target: String) =
            media.filter { it.target == target && it.ready && !it.consumed }.sortedBy { it.at }
        /** Who sent the newest photo or video waiting on a bar: a group's bar names them after a restart. */
        fun newestSender(media: List<Received>, target: String) =
            media.filter { it.target == target && !it.consumed }.maxByOrNull { it.at }?.sender
        private fun receivedFile(id: String) = "in-"+id.toByteArray().sha256Hex()
        fun mediaJson(m: YoMedia) = JSONObject().put("id",Repository.encode(m.id)).put("key",Repository.encode(m.key))
            .put("sha",Repository.encode(m.sha256)).put("size",m.size.toLong()).put("width",m.width.toInt()).put("height",m.height.toInt())
        fun mediaFrom(j: JSONObject) = YoMedia(Repository.decode(j.getString("id")),Repository.decode(j.getString("key")),Repository.decode(j.getString("sha")),j.getLong("size").toUInt(),j.getInt("width").toUShort(),j.getInt("height").toUShort())
    }
}

/**
 * Received photos and videos acknowledged at the hub once stored here (as iOS's `Prefetch.retryAcks`): each fetch
 * counts there, and the blob goes after the last (a 1:1 photo at once, a group's after every member's). Android never
 * did: every photo to an Android phone stayed on the hub until its time ran out. Kept (`NAME`, blob ids in hex, one
 * a line) until the hub answered; a try that failed waits (`Backoff`), one the hub refuses for good is done, a blob
 * already gone (404, 410) too. Added only after the file is stored.
 */
internal class MediaAcks(private val read: () -> ByteArray?, private val write: (ByteArray?) -> Unit) {
    private val waits = HashMap<String, Pair<Int, Long>>()
    /** Acknowledged in this process: never sent again, even if taking it off the list failed (a second
     *  acknowledgement counts as another device's fetch, and could take a photo from it). */
    private val acked = HashSet<String>()

    @Synchronized fun ids(): List<String> = read()?.let { String(it).lines().filter(String::isNotBlank) }.orEmpty() - acked
    @Synchronized fun add(id: String) { val now = ids(); if (id !in now && id !in acked) save(now + id) }
    fun pending() = ids().isNotEmpty()

    @Synchronized private fun save(ids: List<String>) = write(ids.takeIf { it.isNotEmpty() }?.joinToString("\n")?.toByteArray())
    @Synchronized private fun done(id: String) { acked += id; waits.remove(id); runCatching { save(ids()) } }

    /** Each one due acknowledged by [ack] (`now`: elapsed ms), while [going] holds; true when any is done. */
    fun send(now: Long, going: () -> Boolean = { true }, ack: (String) -> Unit): Boolean {
        var any = false
        for (id in ids()) {
            if (!going()) break
            if ((synchronized(this) { waits[id]?.second } ?: 0L) > now) continue
            try {
                ack(id)
            } catch (e: Exception) {
                // Later (no connection, the hub busy): it waits, longer each time. Refused for good: done with it.
                if (e !is YoException || retryLater(e)) {
                    synchronized(this) { val tries = (waits[id]?.first ?: 0) + 1; waits[id] = tries to now + Backoff.waitMs(tries) }
                    continue
                }
            }
            done(id); any = true
        }
        return any
    }

    companion object { const val NAME = "media-acks" }
}

