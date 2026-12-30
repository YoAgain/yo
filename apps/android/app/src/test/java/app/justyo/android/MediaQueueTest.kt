package app.justyo.android

import android.content.ContextWrapper
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import uniffi.yo.*
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch

/** The queue itself with a core of the test's own: photos whose friend's key changed, and an account changed meanwhile. */
class MediaQueueTest {
    private class Kept : Secrets {
        val all = ConcurrentHashMap<String, ByteArray>()
        override fun read(name: String) = all[name]
        @Volatile var full = false
        override fun write(name: String, value: ByteArray) { if (full) throw java.io.IOException("write failed: ENOSPC (No space left on device)"); all[name] = value }
        override fun delete(name: String) { all.remove(name) }
        override fun names() = all.keys.toList()
    }

    /** `send` answers for the photo's number (its id's only byte). */
    private open class Core(private val user: String, val upload: (Int) -> Unit = { }, val answer: (Int) -> Unit) : YoClient(NoHandle) {
        val asked = CopyOnWriteArrayList<Int>()
        /** The queue's looks at the account: it is running. */
        @Volatile var looks = 0
        /** What it took is in its outbox only. */
        @Volatile var waits = false
        override fun sendWaits(target: SendTarget) =
            if (waits) ProductWait(ProductText.WAITING_TO_SEND, ProductText.WAITING_TO_SEND, true) else null
        override fun userId() = user.also { looks++ }
        /** Uploaded for the devices known now: a friend's new one finds it gone. */
        val counted = CopyOnWriteArrayList<Int>()
        override fun uploadMediaTo(target: SendTarget, media: YoMedia, ciphertext: ByteArray): List<YoEvent> {
            counted += media.id.first().toInt(); upload(media.id.first().toInt()); return emptyList()
        }
        /** What each pick was uploaded as: the first chat's (`uploadMediaShared`). Again to the same chat it is uploaded again. */
        val shares = ConcurrentHashMap<String, YoMedia>()
        private val given = ConcurrentHashMap.newKeySet<Pair<String, SendTarget>>()
        override fun uploadMediaShared(target: SendTarget, share: String, media: YoMedia, ciphertext: ByteArray): SharedUpload {
            if (!given.add(share to target)) { upload(media.id.first().toInt()); return SharedUpload(media, emptyList()) }
            return SharedUpload(shares.computeIfAbsent(share) { upload(media.id.first().toInt()); media }, emptyList())
        }
        override fun send(target: SendTarget, kind: MessageKind): List<YoEvent> {
            val photo = (kind as MessageKind.Photo).media.id.first().toInt()
            asked += photo
            answer(photo)
            return emptyList()
        }
        override fun close() = Unit
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val sessions = Sessions<YoClient>()
    private val kept = Kept()
    private val copies = java.io.File(java.nio.file.Files.createTempDirectory("making").toFile(), "copies")
    private val said = CopyOnWriteArrayList<String>()
    private val queue = MediaQueue(ContextWrapper(null), kept, scope, { sessions.now }, { _, _ -> }, { }).also { queue ->
        queue.folder = { copies }
        queue.left = { 0 }
        queue.waiting = { _, what -> said += what.name }
        queue.sent = { _, _, _ -> said += "sent" }
        queue.unsent = { _, on -> said += "unsent $on" }
    }

    /** Photos uploaded, about to be sent: the manifest as a launch finds it. */
    private fun line(owner: String, vararg photos: Int, target: String = "friend", uploaded: Boolean = true, targets: List<String>? = null, sizes: List<Int>? = null) = kept.write("outbox", JSONArray(photos.mapIndexed { at, photo ->
        val media = YoMedia(byteArrayOf(photo.toByte()), ByteArray(1), ByteArray(1), (sizes?.get(at) ?: 1).toUInt(), 8u, 8u)
        JSONObject().put("id", "$photo").put("owner", owner).put("target", targets?.get(at) ?: target).put("media", MediaQueue.mediaJson(media))
            .put("video", false).put("duration", 0).put("held", false).put("uploaded", uploaded).also { kept.write("out-$photo", ByteArray(1)) }
    }).toString().toByteArray())

    /** One photo picked once, for these friends. */
    private fun picked(owner: String, vararg friends: String) = kept.write("outbox", JSONArray(friends.mapIndexed { at, friend ->
        val media = YoMedia(ByteArray(16) { (at + 1).toByte() }, ByteArray(32), ByteArray(32), 1u, 8u, 8u)
        JSONObject().put("id", "${at + 1}").put("owner", owner).put("target", friend).put("media", MediaQueue.mediaJson(media))
            .put("video", false).put("duration", 0).put("held", false).put("uploaded", false).put("share", "pick")
            .also { kept.write("out-${at + 1}", ByteArray(1)) }
    }).toString().toByteArray())

    private fun again(vault: Kept = kept) = MediaQueue(ContextWrapper(null), vault, scope, { sessions.now }, { _, _ -> }, { }).also { it.sent = { _, _, _ -> said += "sent" }; it.folder = { copies }; it.left = { 0 } }
    private val ready = PreparedMedia(ByteArray(8), 8, 8, video = true, duration = 1000)
    private open class Films : YoClient(NoHandle) {
        val sent = CopyOnWriteArrayList<SendTarget>()
        override fun sendWaits(target: SendTarget) = null
        override fun userId() = "A"
        override fun uploadMediaTo(target: SendTarget, media: YoMedia, ciphertext: ByteArray): List<YoEvent> = emptyList()
        override fun uploadMediaShared(target: SendTarget, share: String, media: YoMedia, ciphertext: ByteArray) =
            SharedUpload(media, uploadMediaTo(target, media, ciphertext))
        override fun send(target: SendTarget, kind: MessageKind): List<YoEvent> { sent += target; return emptyList() }
        override fun close() = Unit
    }
    /** Larger than two pieces of a copy. */
    private val film = ByteArray(2_500_000) { (it * 31 shr 3).toByte() }
    private fun recording() = java.io.File(copies.parentFile, "capture.mp4").also { it.writeBytes(film) }
    private suspend fun MediaQueue.film(c: YoClient) = begin(c, "friend", video = true, share = null) { film.inputStream() }
    private suspend fun until(what: suspend () -> Boolean) = withTimeout(10_000) { while (!what()) delay(10) }
    private fun notes() = MediaQueue.readMaking(kept)
    private fun nothingLeft() {
        assertNull(kept.read("making")); assertEquals(emptyList<String>(), copies.list().orEmpty().toList())
    }

    /** Opened, but it never played: the video is still there, also after Yo ended. Played, it is gone for good. */
    @Test fun aVideoIsSeenOnlyOnceItPlayed() = runBlocking {
        val media = YoMedia(ByteArray(16) { 1 }, ByteArray(32), ByteArray(32), 1u, 8u, 8u)
        kept.write("received", JSONArray(listOf(JSONObject().put("id", "v").put("target", "friend").put("sender", "s")
            .put("media", MediaQueue.mediaJson(media)).put("video", true).put("duration", 1000).put("at", 1).put("ready", true)
            .put("consumed", false))).toString().toByteArray())
        kept.write("in-" + "v".toByteArray().sha256Hex(), byteArrayOf(7))
        val told = CopyOnWriteArrayList<String>()
        queue.opened = { told += it.id }
        queue.load()
        val item = queue.received().single()
        assertEquals(listOf<Byte>(7), queue.open(item).toList())
        assertEquals("still on its bar", listOf("v"), queue.received().map { it.id })
        assertEquals("nothing of it is over", emptyList<String>(), told)
        assertEquals("Yo ended before it played", listOf("v"), again().also { it.load() }.received().map { it.id })
        queue.seen(item)
        assertEquals(emptyList<String>(), queue.received().map { it.id }); assertEquals(listOf("v"), told)
        assertEquals("Yo ended while it played", emptyList<String>(), again().also { it.load() }.received().map { it.id })
        assertNull(kept.read("in-" + "v".toByteArray().sha256Hex()))
    }

    /** Home right after the tap: the video is still converted. Yo has something to do, and the worker waits for it. */
    @Test fun leftWhileAVideoIsMadeYoGoesOn() = runBlocking {
        val core = Films(); sessions.begin(core)
        val id = queue.film(core)
        assertTrue(queue.goesOn()); assertTrue(id in queue.unsentIds()); assertEquals(1, queue.unsentOf("A"))
        val converts = kotlinx.coroutines.CompletableDeferred<Unit>()
        val making = async(Dispatchers.Default) { queue.make(core, id, held = false, { false }) { converts.await(); ready } }
        val worker = async(Dispatchers.Default) { queue.settled() }
        delay(1_200); assertTrue(worker.isActive)
        converts.complete(Unit); making.await(); withTimeout(10_000) { worker.await() }
        until { core.sent.size == 1 }; until { !queue.goesOn() }
        nothingLeft()
    }

    /** Yo ended by the system in the middle: the next one makes it anew of its copy and sends it, once. */
    @Test fun endedWhileAVideoIsMadeItIsMadeAgainOnce() = runBlocking {
        val core = Films(); sessions.begin(core)
        val taken = recording()
        queue.begin(core, "friend", video = true, share = null, recording = taken) { taken.inputStream() }
        taken.delete() // the next start clears it away
        val next = again(); val plain = java.io.File(copies.parentFile, "plain")
        assertTrue(next.goesOn())
        // The start's and the worker's at the same time.
        listOf(1, 2).map { async(Dispatchers.Default) { next.remake({ false }) {
            assertTrue(it.camera); assertTrue(next.source(it, plain).readBytes().contentEquals(film)); delay(100); ready
        } } }.forEach { it.await() }
        until { core.sent.size == 1 }; until { !next.goesOn() }
        again().also { it.remake({ true }) { error("made again") }; assertTrue(!it.goesOn()) }
        delay(300); assertEquals(1, core.sent.size)
        nothingLeft()
    }

    /** Nothing readable of it on the disk but the recording itself, and that only until the queue has it. */
    @Test fun theCopyIsEncryptedAndTheRecordingGoes() = runBlocking {
        val core = Films(); sessions.begin(core)
        val taken = recording()
        val id = queue.begin(core, "friend", video = true, share = null, recording = taken) { taken.inputStream() }
        val copy = java.io.File(copies, id).readBytes()
        assertEquals(film.size + 3 * 16, copy.size)
        assertTrue(String(copy, Charsets.ISO_8859_1).indexOf(String(film.copyOfRange(1_000, 1_032), Charsets.ISO_8859_1)) < 0)
        queue.make(core, id, held = true, { true }) { assertEquals(taken, queue.source(it, taken)); ready }
        assertTrue("its copy does under the undo ring", !taken.exists()); assertTrue(java.io.File(copies, id).exists())
        until { core.sent.size == 1 }; until { copies.list().orEmpty().isEmpty() }
        nothingLeft()
    }

    /** A copy cut short, or changed, never passes for whole. */
    @Test fun aCopyCutShortIsNotRead() {
        val sealed = java.io.File(copies.also { it.mkdirs() }, "x"); val plain = java.io.File(copies, "y"); val key = ByteArray(32) { 7 }
        for (size in listOf(0, 1, 1 shl 20, (1 shl 20) + 1, film.size)) {
            SealedCopy.write(film.copyOf(size).inputStream(), sealed, key); SealedCopy.read(sealed, plain, key)
            assertTrue("$size", plain.readBytes().contentEquals(film.copyOf(size)))
        }
        val whole = sealed.readBytes()
        for (cut in listOf(whole.copyOf((1 shl 20) + 16), whole.copyOf(whole.size - 1), whole.copyOf().also { it[5]++ })) {
            sealed.writeBytes(cut)
            assertTrue(runCatching { SealedCopy.read(sealed, plain, key) }.isFailure)
        }
    }

    /** Ended after the queue had it and before it was struck off: the queue's goes, no second one. */
    @Test fun oneTheQueueHasIsNotMadeAgain() = runBlocking {
        val core = Films(); sessions.begin(core)
        val id = queue.film(core)
        queue.pause("friend", sessions.now!!.id)
        queue.make(core, id, held = true, { true }) { ready }
        // Under the undo ring: what the queue has on disk of it goes with that Yo, so it is made anew.
        assertEquals(id, notes().single().id)
        // What that Yo leaves; the queue of this one goes on writing.
        val left = Kept().also { it.all.putAll(kept.all) }
        val ring = JSONArray(String(left.read("outbox")!!))
        ring.getJSONObject(0).put("held", false)
        left.write("outbox", ring.toString().toByteArray())
        val next = again(left)
        next.remake({ true }) { error("made again") }
        assertNull(left.read("making")); assertEquals(0, copies.list().orEmpty().size)
        next.wake(); until { core.sent.isNotEmpty() }; delay(300)
        assertEquals(1, core.sent.size)
    }

    /** Undone under the ring: nothing of it comes back. */
    @Test fun oneUndoneIsNotMadeAgain() = runBlocking {
        val core = Films(); sessions.begin(core)
        val id = queue.film(core)
        queue.pause("friend", sessions.now!!.id)
        queue.make(core, id, held = true, { true }) { ready }
        queue.cancel("friend")
        nothingLeft(); assertTrue(!queue.goesOn())
        again().remake({ true }) { error("made again") }
        assertTrue(core.sent.isEmpty())
    }

    /** Behind, a failed one stays for a few more tries; in front it is said, and over. */
    @Test fun oneThatFailsBehindIsTriedAgain() = runBlocking {
        val core = Films(); sessions.begin(core)
        val id = queue.film(core)
        queue.make(core, id, held = true, { false }) { error("no encoder") }
        assertTrue(queue.goesOn())
        repeat(5) { queue.remake({ false }) { error("no encoder") } }
        assertEquals(MediaQueue.MAKE_TRIES, notes().single().tries)
        assertTrue("the worker ends", !queue.goesOn()); assertTrue("told as not sent", id in queue.unsentIds())
        assertTrue(runCatching { queue.remake({ true }) { error("no encoder") } }.isFailure)
        nothingLeft(); assertTrue(queue.unsentIds().isEmpty())
    }

    /** The phone is full as it is noted: said at once, the recording stays, and it goes once there is room. */
    @Test fun aFullPhoneSaysSoAndKeepsTheRecording() = runBlocking {
        val core = Films(); sessions.begin(core)
        queue.load()
        StorageFull.written()
        val taken = recording()
        kept.full = true
        try {
            val id = queue.begin(core, "friend", video = true, share = null, recording = taken) { throw java.io.IOException("write failed: ENOSPC (No space left on device)") }
            assertTrue("said at once", StorageFull.now); assertTrue(taken.exists())
            assertTrue(runCatching { queue.make(core, id, held = false, { true }) { ready } }.isFailure)
            assertTrue("still there", taken.exists()); assertTrue(core.sent.isEmpty()); assertTrue(id in queue.unsentIds())
        } finally { kept.full = false }
        queue.free = { 2_000_000 }
        assertTrue("the hint stays", !queue.roomy())
        queue.remake({ true }) { error("made for nothing") }
        queue.free = { Long.MAX_VALUE }
        assertTrue(queue.roomy())
        queue.remake({ true }) { assertEquals(taken, queue.source(it, taken)); ready }
        until { core.sent.size == 1 }
        assertTrue(!taken.exists()); nothingLeft()
        StorageFull.written(); Unit
    }

    /** Signed out while it was made: its files are gone, so it fails, and nobody hears of that ("Video is too large"). */
    @Test fun signedOutNobodyHearsThatItFailed() = runBlocking {
        val core = Films(); sessions.begin(core)
        val id = queue.begin(core, "friend", video = true, share = null) { byteArrayOf(1).inputStream() }
        queue.make(core, id, held = false, { true }) { queue.clear(); kept.all.clear(); error("its file is gone") }
        assertTrue(core.sent.isEmpty()); nothingLeft()
    }

    /** Signed out or the account deleted: note, copy and recording go, also what is still being made. */
    @Test fun signedOutNothingOfItStays() = runBlocking {
        val core = Films(); sessions.begin(core)
        val taken = recording()
        val id = queue.begin(core, "friend", video = true, share = null, recording = taken) { taken.inputStream() }
        val converts = kotlinx.coroutines.CompletableDeferred<Unit>()
        val making = async(Dispatchers.Default) { runCatching { queue.make(core, id, held = false, { true }) { converts.await(); ready } } }
        delay(100); queue.clear(); kept.all.clear()
        converts.complete(Unit); making.await()
        assertTrue(!taken.exists()); assertTrue(core.sent.isEmpty()); nothingLeft()
    }

    /** Its copy not finished as Yo ended: said, never dropped without a word. */
    @Test fun oneWithoutItsCopyIsSaid() = runBlocking {
        val core = Films(); sessions.begin(core)
        queue.begin(core, "friend", video = true, share = null) { throw java.io.FileNotFoundException() }
        val next = again()
        assertTrue("nothing to do behind", !next.goesOn()); assertEquals(1, next.unsentIds().size)
        assertTrue(runCatching { next.remake({ true }) { next.source(it, java.io.File(copies, "z")); ready } }.isFailure)
        nothingLeft()
    }

    /** Picked once, for three friends: uploaded once, and each one's Yo names that. One friend who waits holds up nobody. */
    @Test fun onePickForSeveralFriendsIsUploadedOnce() = runBlocking {
        val uploads = CopyOnWriteArrayList<Int>()
        val waiting = java.util.concurrent.atomic.AtomicBoolean(true)
        val core = object : Core("A", upload = { uploads += it }, answer = { }) {
            override fun send(target: SendTarget, kind: MessageKind): List<YoEvent> {
                if (waiting.get() && (target as SendTarget.Contact).id == "two") throw YoException.Unconfirmed()
                return super.send(target, kind)
            }
        }
        sessions.begin(core)
        picked("A", "one", "two", "three")
        queue.wake()
        until("two went") { queue.went("1") == true && queue.went("3") == true }
        assertEquals("the second waits", false, queue.went("2"))
        assertEquals("one upload", 1, uploads.size)
        // Yo ended meanwhile: what it shares is known after it, too.
        val saved = JSONArray(String(kept.all.getValue("outbox"))).getJSONObject(0)
        assertEquals("pick", saved.getString("share"))
        assertTrue(saved.has("via"))
        waiting.set(false)
        queue.confirmed("two")
        until("the second went") { queue.went("2") == true }
        assertEquals(1, uploads.size)
        assertEquals("the same photo for each, once", List(3) { uploads.single() }, core.asked)
    }

    /** It waited until the upload it shares was closed: its own, under another id, and nothing said of it. */
    @Test fun oneTooLateIsUploadedForItself() = runBlocking {
        val uploads = CopyOnWriteArrayList<Int>()
        // Only the first: its own gets a random id, which may begin with the same byte.
        val late = java.util.concurrent.atomic.AtomicBoolean(true)
        val core = Core("A", upload = { uploads += it }) { if (late.getAndSet(false)) throw YoException.MediaClosed() }
        core.shares["pick"] = YoMedia(ByteArray(16) { 9 }, ByteArray(32), ByteArray(32), 1u, 8u, 8u)
        sessions.begin(core)
        picked("A", "one")
        queue.wake()
        until("went") { queue.went("1") == true && "sent" in said }
        assertEquals(listOf("sent"), said)
        assertNull(Problems.text.value)
        assertEquals("the shared one, then its own", 2, core.asked.size)
        assertEquals("one upload of its own", 1, uploads.size)
    }

    /** What a shared upload does as its second try runs beside it: [first] waits and fails when that one is there, [both] get there. */
    private fun besideShared(first: Boolean, second: Boolean) = runBlocking {
        val own = CopyOnWriteArrayList<String>(); val again = java.util.concurrent.atomic.AtomicInteger()
        val core = object : Core("A", answer = { }) {
            override fun uploadMediaShared(target: SendTarget, share: String, media: YoMedia, ciphertext: ByteArray): SharedUpload {
                val way = checkNotNull(UploadRace.current.get()); val friend = (target as SendTarget.Contact).id
                if (way.second) {
                    assertFalse("not in line behind the first", share == "pick")
                    own += friend
                    if (!second) throw YoException.Network("gone")
                    return SharedUpload(media, emptyList())
                }
                // Only the first friend's hangs, once.
                if (friend != "one" || again.getAndIncrement() > 0) return super.uploadMediaShared(target, share, media, ciphertext)
                way.race.begin(UploadRace.Lines(okhttp3.OkHttpClient(), okhttp3.OkHttpClient()))
                val end = System.nanoTime() + 5_000_000_000
                while (way.race.under && System.nanoTime() < end) Thread.sleep(5)
                if (first) return super.uploadMediaShared(target, share, media, ciphertext)
                assertEquals("ended for the one that is there", second, way.over)
                throw YoException.Network("ended")
            }
        }
        sessions.begin(core)
        picked("A", "one", "two")
        queue.wake()
        if (!first && !second) {
            until("both failed, it waits") { again.get() == 1 && queue.went("1") == false && queue.went("2") == true }
            android.os.SystemClock.now += Backoff.waitMs(1) + 1
            queue.retry()
        }
        until("both went") { queue.went("1") == true && queue.went("2") == true && said.count { it == "sent" } == 2 }
        assertEquals("one second try", listOf("one"), own)
        assertEquals("a Yo for each, once", 2, core.asked.size)
        assertEquals("sent", 2, said.count { it == "sent" })
        // There by the second alone, the first friend's Yo names that; else both name the shared one.
        if (second && !first) assertTrue(core.asked.contains(1))
        else assertEquals("one upload for both", 1, core.asked.toSet().size)
        until("nothing kept") { kept.names().none { it.startsWith("out-") } }
    }
    /** Whatever it is, however it was picked: its number of fetches is named once its Yo is with the hub, which only then
     *  names a friend's new device. Never uploaded for those known before. */
    @Test fun nothingIsUploadedForTheDevicesKnownBefore() = runBlocking {
        val core = Core("A", answer = { }); sessions.begin(core)
        line("A", 1, 2, 3, uploaded = false, targets = listOf("one", "group:g", "one"))
        queue.wake()
        until("all went") { said.count { it == "sent" } == 3 }
        assertEquals("not for a number", emptyList<Int>(), core.counted)
        assertEquals("each open, none shared", setOf("1", "2", "3"), core.shares.keys)
    }

    @Test fun aSecondTryBesideASharedUploadIsThereFirst() = besideShared(first = false, second = true)
    @Test fun aSecondTryAndTheSharedUploadAreBothThere() = besideShared(first = true, second = true)
    @Test fun aSecondTryFailsAndTheSharedUploadIsThere() = besideShared(first = true, second = false)
    @Test fun aSharedUploadAndItsSecondTryFailAndItGoesLater() = besideShared(first = false, second = false)

    /** A photo counts as gone a moment before it is said: what is [said] is waited for too. */
    private suspend fun until(what: String, done: suspend () -> Boolean) = try {
        withTimeout(10_000) { while (!done()) delay(10) }
    } catch (e: kotlinx.coroutines.TimeoutCancellationException) { throw AssertionError("$what: $said", e) }

    @Before fun clean() = Problems.clear()
    @After fun end() { copies.parentFile?.deleteRecursively(); scope.cancel(); Problems.clear() }

    /** The first is in the core's outbox (`Held`), the second never was (`Unconfirmed`): it waits here, said as that and
     *  not as a failure, and goes with the confirmation, without a tap. Each once. */
    @Test fun twoPhotosToANewKeyGoOnceItIsConfirmed() = runBlocking {
        var confirmed = false
        val core = Core("A") { photo ->
            if (!confirmed) throw if (photo == 1) YoException.Held() else YoException.Unconfirmed()
        }
        sessions.begin(core)
        line("A", 1, 2)
        queue.wake()
        until("both told") { said.size == 2 }
        assertEquals(listOf("CONFIRM_NEW_KEY", "CONFIRM_NEW_KEY"), said)
        assertEquals("in the core's outbox: not sent, no toast", false, queue.went("1"))
        assertEquals("in line here: the same", false, queue.went("2"))
        assertNull("nothing failed", Problems.text.value)
        assertTrue("still in line", queue.isWaiting("2"))

        // Looked at again meanwhile (a Yo came, Yo opened): neither told again nor asked of the core.
        queue.wake(); delay(200)
        assertEquals(listOf(1, 2), core.asked)

        confirmed = true
        queue.confirmed("friend") // `Repository.confirm`
        until("the second went") { said.last() == "sent" }
        assertEquals(true, queue.went("2"))
        assertEquals("the first is the outbox's, never sent again", listOf(1, 2, 2), core.asked)
        assertEquals(listOf("CONFIRM_NEW_KEY", "CONFIRM_NEW_KEY", "sent"), said)
    }

    /** A photo to one friend goes while a video to another is still on its way up; and of two videos one waits for the other. */
    @Test fun aSmallOneWaitsForNoLargeOne() = runBlocking {
        val over = CountDownLatch(1); val up = java.util.concurrent.atomic.AtomicInteger(); val most = java.util.concurrent.atomic.AtomicInteger()
        val core = Core("A", upload = { photo ->
            if (photo < 3) { most.accumulateAndGet(up.incrementAndGet(), ::maxOf); over.await(); up.decrementAndGet() }
        }) { }
        sessions.begin(core)
        line("A", 1, 2, 3, uploaded = false, targets = listOf("a", "b", "c"), sizes = listOf(9_000_000, 3_000_000, 75_000))
        queue.wake()
        until("the small one went") { queue.went("3") == true }
        assertEquals(listOf(3), core.asked); assertNull(queue.went("1"))
        over.countDown()
        until("all went") { queue.went("1") == true && queue.went("2") == true }
        assertEquals("one large one at a time", 1, most.get())
        assertEquals("each once", listOf(1, 2, 3), core.asked.sorted())
    }

    /** The [first] uploads to begin (friends' begin in any order) hang until [over], each looked at as on a phone
     *  ([Unanswered.Upload], its times a hundredth) with Yo not in front, where nobody gives them up. [leaves]: the bytes that
     *  left the phone so far. */
    private inner class Hanging(private val first: Int, private val leaves: () -> Long = { 0 }) {
        val over = CountDownLatch(1); val begun = CopyOnWriteArrayList<Int>()
        private val up = java.util.concurrent.atomic.AtomicInteger(); val most = java.util.concurrent.atomic.AtomicInteger()
        private val lines = HubLines { okhttp3.OkHttpClient() }
        private val looks = app.justyo.android.Unanswered(lines, front = { false }, there = { false }, ready = { })
        val core = Core("A", upload = { photo ->
            val hangs = synchronized(begun) { begun += photo; begun.size <= first }
            most.accumulateAndGet(up.incrementAndGet(), ::maxOf)
            if (hangs) {
                val call = lines.up.newCall(okhttp3.Request.Builder().url("http://127.0.0.1/").build())
                val watch = looks.Upload(call, lines.up, true, 100, 30, UploadRace.current.get()!!.race, 50, sent = leaves)
                try { over.await() } finally { watch.end() }
            }
            up.decrementAndGet()
        }) { }
        init { sessions.begin(core) }
        /** All but those that hang went. */
        suspend fun othersWent(photos: IntRange) {
            until("the others went") { photos.count { queue.went("$it") == true } == photos.count() - first }
            assertTrue("those hang", begun.take(first).none { it in core.asked })
        }
        suspend fun allWent(photos: IntRange) {
            over.countDown()
            until("all went") { photos.all { queue.went("$it") == true } }
            assertEquals("each up once", photos.toList(), begun.sorted()); assertEquals("each sent once", photos.toList(), core.asked.sorted())
        }
    }

    /** Two small ones hang, silent: the others go meanwhile. */
    @Test fun smallOnesThatHangHoldUpNoOther() = runBlocking {
        val hang = Hanging(2)
        line("A", 1, 2, 3, 4, uploaded = false, targets = listOf("a", "b", "c", "d"))
        queue.wake()
        hang.othersWent(1..4)
        hang.allWent(1..4)
    }

    @Test fun aLargeOneThatHangsHoldsUpNoOther() = runBlocking {
        val hang = Hanging(1)
        line("A", 1, 2, 3, uploaded = false, targets = listOf("a", "b", "c"), sizes = listOf(9_000_000, 3_000_000, 2_000_000))
        queue.wake()
        hang.othersWent(1..3)
        hang.allWent(1..3)
    }

    /** What still leaves is only slow: nothing is put on its line. */
    @Test fun oneOnlySlowKeepsItsPlace() = runBlocking {
        val began = System.nanoTime()
        val hang = Hanging(5) { (System.nanoTime() - began) / 1_000_000 * (2 * QUIET / 100) }
        line("A", 1, 2, 3, 4, 5, uploaded = false, targets = listOf("a", "b", "c", "d", "e"), sizes = listOf(1, 1, 9_000_000, 9_000_000, 1))
        queue.wake()
        until("they are on their way") { hang.begun.size == 3 }
        delay(1_500); assertEquals("two small, one large", 3, hang.begun.size)
        hang.allWent(1..5)
    }

    /** Nothing gets through: one more begins, not all of them, with their videos in memory. */
    @Test fun ofManyThatHangOnlyOneMoreBegins() = runBlocking {
        val hang = Hanging(8)
        line("A", 1, 2, 3, 4, 5, 6, 7, 8, uploaded = false, targets = (1..8).map { "f$it" }, sizes = List(8) { if (it < 4) 9_000_000 else 1 })
        queue.wake()
        until("they are on their way") { hang.begun.size >= 3 }
        delay(1_500); assertTrue("the hub takes 4: ${hang.most}", hang.most.get() <= 4)
        hang.allWent(1..8)
        assertTrue("the hub takes 4: ${hang.most}", hang.most.get() <= 4)
    }

    /** Its place is another's, not its turn: what comes after it to the same friend still waits for it. */
    @Test fun whatIsBehindOneThatHangsStillWaits() = runBlocking {
        val hang = Hanging(1)
        line("A", 1, 2, 3, uploaded = false, targets = listOf("a", "a", "a"))
        queue.wake()
        until("it is on its way") { hang.begun.size == 1 }
        delay(1_000); assertEquals(listOf(1), hang.begun); assertEquals(emptyList<Int>(), hang.core.asked)
        hang.allWent(1..3)
        assertEquals("in order", listOf(1, 2, 3), hang.core.asked)
    }

    /** What each friend got, in order, over a line on which `slow` hangs until [free]. The core uploads one at a time per pick;
     *  the same pick twice to one friend is an upload of its own. */
    private inner class SlowLine(private val slow: String, private val items: List<Pair<String, String>>) : YoClient(NoHandle) {
        val got = ConcurrentHashMap<String, List<String>>(); val uploads = CopyOnWriteArrayList<String>()
        private val open = CountDownLatch(1); private val up = java.util.concurrent.atomic.AtomicInteger(); val most = java.util.concurrent.atomic.AtomicInteger()
        private val turns = ConcurrentHashMap<String, Any>(); private val there = ConcurrentHashMap<String, Pair<YoMedia, MutableSet<String>>>()
        init {
            sessions.begin(this)
            kept.write("outbox", JSONArray(items.mapIndexed { at, (friend, pick) ->
                val media = YoMedia(ByteArray(16) { at.toByte() }, ByteArray(32), ByteArray(32), 1u, 8u, 8u)
                kept.write("out-$at", ByteArray(1))
                JSONObject().put("id", "$at").put("owner", "A").put("target", friend).put("media", MediaQueue.mediaJson(media))
                    .put("video", false).put("duration", 0).put("held", false).put("uploaded", false).put("share", pick)
            }).toString().toByteArray())
            queue.wake()
        }
        fun free() = open.countDown()
        private fun friend(target: SendTarget) = (target as SendTarget.Contact).id
        override fun sendWaits(target: SendTarget) = null
        override fun userId() = "A"
        override fun uploadMediaTo(target: SendTarget, media: YoMedia, ciphertext: ByteArray): List<YoEvent> {
            val pick = items[media.id.first().toInt()].second
            uploads += pick; most.accumulateAndGet(up.incrementAndGet(), ::maxOf)
            if (pick == slow) open.await()
            up.decrementAndGet()
            return emptyList()
        }
        override fun uploadMediaShared(target: SendTarget, share: String, media: YoMedia, ciphertext: ByteArray) =
            synchronized(turns.getOrPut(share) { Any() }) {
                val one = there[share]
                if (one != null && one.second.add(friend(target))) return@synchronized SharedUpload(one.first, emptyList())
                uploadMediaTo(target, media, ciphertext)
                if (one == null) there[share] = media to mutableSetOf(friend(target))
                SharedUpload(media, emptyList())
            }
        override fun send(target: SendTarget, kind: MessageKind): List<YoEvent> {
            got.merge(friend(target), listOf(items[(kind as MessageKind.Photo).media.id.first().toInt()].second)) { a, b -> a + b }
            return emptyList()
        }
        override fun close() = Unit
    }

    /** Three photos for eight friends, the third slow: each has the first two meanwhile, and the third once, in order. */
    @Test fun aSlowPhotoHoldsUpNoOther() = runBlocking {
        val friends = (1..8).map { "f$it" }
        val line = SlowLine("p3", friends.flatMap { friend -> listOf("p1", "p2", "p3").map { friend to it } })
        until("the first two are with everyone: ${line.got}") { friends.all { line.got[it] == listOf("p1", "p2") } }
        assertEquals("each once", listOf("p1", "p2", "p3"), line.uploads.sorted())
        line.free()
        until("all") { friends.all { line.got[it] == listOf("p1", "p2", "p3") } }
        assertEquals(3, line.uploads.size); assertTrue("the hub takes 4: ${line.most}", line.most.get() <= 4)
    }

    /** One whose answer does not come, and nothing else to do for so long that the queue looks by itself only every eight
     *  seconds (at 6 and 14). */
    private inner class Unanswered : Films() {
        private val open = CountDownLatch(1)
        fun answer() = open.countDown()
        override fun uploadMediaTo(target: SendTarget, media: YoMedia, ciphertext: ByteArray): List<YoEvent> {
            if ((target as SendTarget.Contact).id == "slow") open.await()
            return emptyList()
        }
        override fun fetchMedia(media: YoMedia) = ByteArray(1)
        val friends get() = sent.map { (it as SendTarget.Contact).id }
        suspend fun tap(friend: String) = queue.make(this, queue.begin(this, friend, video = true, share = null) { film.inputStream() }, held = true, { true }) { ready }
        suspend fun waits() { sessions.begin(this); tap("slow"); delay(7_000) }
    }

    /** Tapped meanwhile, it goes after its undo ring, not when the queue next looks by itself. */
    @Test fun oneTappedBesideAnUnansweredOneGoesAtOnce() = runBlocking {
        val core = Unanswered(); core.waits()
        core.tap("quick")
        withTimeout(4_000) { while (core.sent.isEmpty()) delay(10) }
        assertEquals(listOf("quick"), core.friends)
        core.answer(); until { core.friends == listOf("quick", "slow") }
    }

    /** A photo that comes meanwhile is fetched at once. */
    @Test fun oneReceivedBesideAnUnansweredOneIsFetchedAtOnce() = runBlocking {
        val core = Unanswered(); core.waits()
        queue.expect("1", "friend", "friend", MessageKind.Photo(YoMedia(ByteArray(16), ByteArray(32), ByteArray(32), 1u, 8u, 8u)), 1)
        withTimeout(3_000) { while (queue.received().none { it.ready }) delay(10) }
        core.answer(); until { core.friends == listOf("slow") }
    }

    /** Over a fast line with a long way the next to a friend goes up as the one before has left the phone, not only once its
     *  answer is here; its Yo waits for the order. */
    @Test fun theNextGoesUpOnceTheOneBeforeLeftThePhone() = runBlocking {
        val left = java.util.concurrent.atomic.AtomicLong(500)
        queue.left = left::get
        val line = SlowLine("a", listOf("a", "b", "c").map { "f1" to it })
        until("the first") { line.uploads.size == 1 }
        delay(400); assertEquals("on a weak line it has all of it", listOf("a"), line.uploads)
        left.addAndGet(1) // its one byte
        until("the others meanwhile: ${line.uploads}") { line.uploads == listOf("a", "b", "c") }
        delay(100); assertNull("none before the first", line.got["f1"])
        line.free()
        until("all") { line.got["f1"] == listOf("a", "b", "c") }
        assertEquals(3, line.uploads.size)
    }

    /** Friends who wait for one slow pick take no place from other photos, nor does the next to one of them. */
    @Test fun whoWaitsForASharedUploadTakesNoPlace() = runBlocking {
        val line = SlowLine("s", (1..4).map { "f$it" to "s" } + ("f1" to "t") + (5..7).map { "f$it" to "for f$it" })
        until("the others went: ${line.got}") { (5..7).all { line.got["f$it"] == listOf("for f$it") } }
        delay(100); assertEquals("once, and nothing of what comes after it", listOf("s"), line.uploads.filter { it.length == 1 })
        line.free()
        until("all") { line.got["f1"] == listOf("s", "t") && (2..4).all { line.got["f$it"] == listOf("s") } }
        assertEquals(5, line.uploads.size)
    }

    /** The same photo twice to one friend is two Yos. */
    @Test fun theSamePhotoTwiceGoesTwice() = runBlocking {
        val line = SlowLine("", listOf("f1" to "p", "f1" to "p"))
        until("both") { line.got["f1"] == listOf("p", "p") }
        assertEquals(2, line.uploads.size)
    }

    /** What is ready to go to the friend first still goes first, though the later one is up long before. */
    @Test fun theirOrderStays() = runBlocking {
        val over = CountDownLatch(1); val second = CountDownLatch(1)
        val core = Core("A", upload = { photo -> if (photo == 1) over.await() else second.countDown() }) { }
        sessions.begin(core)
        val left = java.util.concurrent.atomic.AtomicLong(); queue.left = { left.getAndAdd(9_000_000) } // the first has left the phone
        line("A", 1, 2, uploaded = false, sizes = listOf(9_000_000, 75_000))
        queue.wake()
        second.await(); delay(300)
        assertEquals("the first is still on its way", emptyList<Int>(), core.asked)
        over.countDown()
        until("both went") { queue.went("2") == true }
        assertEquals(listOf(1, 2), core.asked)
    }

    /** Yo is left during an upload: its worker stays until it went, comes again for one without a network, and not for one
     *  that waits for a tap or for someone. */
    @Test fun aWorkerStaysUntilAllWent() = runBlocking {
        val over = CountDownLatch(1); var answer: Exception? = null
        sessions.begin(Core("A", upload = { over.await(); answer?.let { throw it } }) { })
        assertEquals("nothing there", false, queue.goesOn())
        val fresh = MediaQueue(ContextWrapper(null), kept, scope, { sessions.now }, { _, _ -> }, { }).also { it.folder = { copies } }
        line("A", 1, uploaded = false)
        assertTrue(fresh.goesOn())
        val worker = async(Dispatchers.Default) { fresh.settled(); fresh.goesOn() }
        delay(1_500); assertTrue("still on its way", worker.isActive)
        over.countDown()
        assertEquals("all went", false, withTimeout(10_000) { worker.await() })
        for ((e, more) in listOf(YoException.Network("gone") to true, YoException.Unconfirmed() to false, YoException.Refused(400u) to false)) {
            answer = e; kept.all.clear(); line("A", 1, uploaded = false)
            val next = MediaQueue(ContextWrapper(null), kept, scope, { sessions.now }, { _, _ -> }, { }).also { it.folder = { copies } }
            withTimeout(10_000) { next.settled() }
            assertEquals("$e", more, next.goesOn())
        }
    }

    /** "Yo Not Sent Yet" is for what this phone has to do: not for one that waits for its receiver, nor another account's. */
    @Test fun whatWaitsForSomeoneIsNotUnsent() = runBlocking {
        sessions.begin(Core("A", upload = { if (it == 1) throw YoException.Network("gone") }) { throw YoException.Unconfirmed() })
        line("A", 1, 2, uploaded = false, targets = listOf("friend", "other")); queue.wake()
        until("the second waits for its friend") { queue.unsentIds() == setOf("1") }
        sessions.end(); sessions.begin(Core("B") { })
        assertEquals(emptySet<String>(), queue.unsentIds())
    }

    /** Past the hub's limit (`429`): the photo waits for the hub, never "Not Sent", and goes by itself. */
    @Test fun aPhotoPastTheHubsLimitWaitsAndGoes() = pastTheLimit { android.os.SystemClock.now += Backoff.waitMs(1) + 1 }

    /** A tap on the banner ("Too Many Tries") sends it now, not after its wait. */
    @Test fun aTapSendsWhatWaitsForTheHubNow() = pastTheLimit { queue.retry() }

    private fun pastTheLimit(then: suspend () -> Unit) = runBlocking {
        var limited = true
        val uploads = CopyOnWriteArrayList<Int>()
        sessions.begin(Core("A", upload = { uploads += it; if (limited) throw YoException.Refused(429.toUShort()) }) { })
        line("A", 1, uploaded = false)
        queue.wake()
        until("told") { said.isNotEmpty() }
        assertEquals("not sent yet", false, queue.went("1"))
        queue.wake(); delay(1_500)
        assertEquals("never asked again before its time", listOf(1), uploads)
        limited = false
        then()
        until("went") { queue.went("1") == true && "sent" in said }
        assertEquals(listOf("WAITING_TO_SEND", "sent"), said)
        assertEquals(listOf(1, 1), uploads)
    }

    /** Without a network it never is "Not Sent", however often it was tried, and goes as one comes, not after its wait. */
    @Test fun aPhotoWithoutANetworkGoesAsOneComes() = runBlocking {
        var offline = true
        val uploads = CopyOnWriteArrayList<Int>()
        sessions.begin(Core("A", upload = { uploads += it; if (offline) throw YoException.Network("gone") }) { })
        line("A", 1, uploaded = false)
        queue.wake()
        for (tries in 1..Backoff.UPLOAD_TRIES * 2) {
            until("try $tries") { uploads.size == tries && queue.went("1") == false }
            if (tries < Backoff.UPLOAD_TRIES * 2) queue.connected()
        }
        assertEquals("told once", listOf("WAITING_TO_SEND"), said)
        offline = false
        queue.connected()
        until("went") { queue.went("1") == true && "sent" in said }
        assertEquals(listOf("WAITING_TO_SEND", "sent"), said)
    }

    /** The network comes while a try is still on the one before, the photo's first or a later one: that try's end says
     *  nothing, and it goes again at once, not after its wait. The clock stands still. */
    @Test fun aNetworkThatComesDuringATryIsNotMissed() = runBlocking {
        for (sends in listOf(false, true)) for (before in 0..1) {
            said.clear()
            val (trying, over) = CountDownLatch(1) to CountDownLatch(1)
            val tries = java.util.concurrent.atomic.AtomicInteger()
            val answer = { _: Int ->
                val at = tries.getAndIncrement()
                if (at < before) throw YoException.Network("none")
                if (at == before) { trying.countDown(); over.await(); throw YoException.Network("the one before") }
            }
            sessions.begin(if (sends) Core("A", answer = answer) else Core("A", upload = answer) { })
            line("A", 1, uploaded = sends)
            queue.wake()
            if (before > 0) { until("waits") { said.size == 1 }; queue.connected() }
            trying.await()
            queue.connected()
            over.countDown()
            until("went, a send $sends, $before before") { queue.went("1") == true && "sent" in said }
            assertEquals(before + 2, tries.get())
            assertEquals(List(before) { "WAITING_TO_SEND" } + "sent", said)
            sessions.end(); queue.clear(); kept.all.clear()
        }
    }

    /** Back in front, Yo asks for what met no network at once and by itself: a network may have come unheard. */
    @Test fun backInFrontItGoesAtOnce() {
        val repository = java.io.File("src/main/java/app/justyo/android/Repository.kt").readText()
        val active = repository.substringAfter("    fun active(on: Boolean) {\n").substringBefore("\n    }\n")
        assertTrue(active, "\n        if (on && client != null) command { media.connected() }\n" in active)
    }

    /** One that waits, and one uploaded behind it, is not "Sending" on its bar; one under its undo ring or going is. */
    @Test fun whatWaitsIsNotSending() = runBlocking {
        var answer: Exception? = YoException.Network("gone")
        sessions.begin(Core("A") { answer?.let { throw it } })
        line("A", 1, 2)
        queue.load()
        assertEquals(listOf("1", "2"), queue.thumbnails.value["friend"]?.map { it.id })
        queue.wake()
        until("waits") { said == listOf("WAITING_TO_SEND") }
        assertEquals(emptyMap<String, Any>(), queue.thumbnails.value)
        answer = null
        queue.connected()
        until("both went") { queue.went("2") == true }
        assertEquals(emptyMap<String, Any>(), queue.thumbnails.value)
    }

    /** Nothing could be saved for now: it waits, so the banner does not say "Not Sent". */
    @Test fun whatIsTriedAgainIsNotSaidToBeNotSent() = runBlocking {
        sessions.begin(Core("A", upload = { throw YoException.Save("busy") }) { })
        line("A", 1, uploaded = false)
        queue.wake()
        until("waits") { said == listOf("WAITING_TO_SEND") }
        assertEquals(productProblemText(ProductProblem.FAILED, Words), Problems.text.value)
    }

    /** A hub that only answers errors: "Waiting to Send" up to the last try, then it waits for a tap, which sends it. */
    @Test fun aHubThatOnlyAnswersErrorsEndsInATap() = runBlocking {
        var broken = true
        val uploads = CopyOnWriteArrayList<Int>()
        sessions.begin(Core("A", upload = { uploads += it; if (broken) throw YoException.Refused(503.toUShort()) }) { })
        line("A", 1, uploaded = false)
        // Two tries are left as Yo starts.
        val saved = JSONArray(String(kept.all.getValue("outbox")))
        saved.getJSONObject(0).put("missed", true).put("tries", Backoff.UPLOAD_TRIES - 2)
        kept.write("outbox", saved.toString().toByteArray())
        queue.wake()
        until("waits") { said == listOf("WAITING_TO_SEND") }
        android.os.SystemClock.now += Backoff.waitMs(Backoff.UPLOAD_TRIES) + 1
        until("its last") { said == listOf("WAITING_TO_SEND", "unsent true") }
        android.os.SystemClock.now += Backoff.waitMs(Backoff.UPLOAD_TRIES) + 1
        queue.connected(); queue.wake(); delay(1_500)
        assertEquals("not by itself any more", 2, uploads.size)
        broken = false
        queue.retry("friend")
        until("went") { queue.went("1") == true && "sent" in said }
        assertEquals(listOf("WAITING_TO_SEND", "unsent true", "sent", "unsent false").sorted(), said.sorted())
    }

    /** The core took it, the hub did not yet (no network, a limit): whoever shared it is not told that it went. */
    @Test fun oneInTheOutboxOnlyHasNotGone() = runBlocking {
        val core = Core("A") { }.also { it.waits = true }
        sessions.begin(core)
        line("A", 1)
        queue.wake()
        until("taken") { said == listOf("sent") }
        assertEquals(false, queue.went("1"))
    }

    /** Confirmed on another device: found at a wake after a while. */
    @Test fun aKeyConfirmedElsewhereIsFound() = runBlocking {
        var confirmed = false
        sessions.begin(Core("A") { if (!confirmed) throw YoException.Unconfirmed() })
        line("A", 1)
        queue.wake()
        until("waits") { said.size == 1 }
        confirmed = true
        android.os.SystemClock.now += Backoff.CONFIRM_MS + 1
        queue.wake()
        until("went") { queue.went("1") == true }
    }

    /** Whether the queue is at rest: after its last look (2 s after the try) none at the account any more, as it would have
     *  4 s later. */
    private suspend fun rests(core: Core): Boolean { delay(3_000); val before = core.looks; delay(5_000); return core.looks == before }

    /** Only the hub's word, no new network: tried again, but not over and over. */
    @Test fun theHubsWordAloneIsBounded() = runBlocking {
        val uploads = CopyOnWriteArrayList<Int>()
        sessions.begin(Core("A", upload = { uploads += it; throw YoException.Network("gone") }) { })
        line("A", 1, uploaded = false)
        queue.wake()
        until("told") { said.isNotEmpty() }
        repeat(30) { queue.connected(sure = false); delay(20) }
        assertTrue("tried again: ${uploads.size}", uploads.size in 2 until Backoff.UPLOAD_TRIES)
        assertEquals("told once, never as not sent", listOf("WAITING_TO_SEND"), said)
    }

    /** It waited for their key, was asked again and met no connection: it waits for that now, says so, and goes. */
    @Test fun aWaitOverIsNoWait() = runBlocking {
        var answer: Exception? = YoException.Unconfirmed()
        val core = Core("A") { answer?.let { throw it } }
        sessions.begin(core)
        line("A", 1)
        queue.wake()
        until("waits") { said.size == 1 }
        answer = YoException.Network("gone")
        android.os.SystemClock.now += Backoff.CONFIRM_MS + 1
        queue.wake()
        until("told what it waits for now") { said == listOf("CONFIRM_NEW_KEY", "WAITING_TO_SEND") }
        answer = null
        android.os.SystemClock.now += Backoff.waitMs(1) + 1
        until("went by itself") { queue.went("1") == true }
    }

    /** Its upload waited for their update; once it is up it is on its way, before its Yo's answer. */
    @Test fun anUploadThatWaitedIsOnItsWayOnceUp() = runBlocking {
        var old = true
        val (sending, over) = CountDownLatch(1) to CountDownLatch(1)
        sessions.begin(Core("A", upload = { if (old) throw YoException.Outdated() }) { sending.countDown(); over.await() })
        line("A", 1, uploaded = false)
        queue.wake()
        until("waits") { said.size == 1 }
        assertEquals(false, queue.went("1"))
        old = false
        android.os.SystemClock.now += Backoff.CONFIRM_MS + 1
        queue.wake()
        sending.await()
        assertNull(queue.went("1"))
        over.countDown()
        until("went") { queue.went("1") == true }
    }

    /** One behind it to the same friend waits with it: told so at once, and the queue rests. */
    @Test fun whatIsBehindAWaitingOneWaitsWithIt() = runBlocking {
        val core = Core("A") { throw YoException.Unconfirmed() }
        sessions.begin(core)
        line("A", 1, 2)
        queue.wake()
        until("waits") { said.size == 1 }
        assertEquals("behind it", false, queue.went("2"))
        assertTrue("at rest", rests(core))
        assertEquals("never passes it", listOf(1), core.asked)
    }

    /** The same behind one that waits for a tap. */
    @Test fun whatIsBehindARefusedOneKeepsNothingAwake() = runBlocking {
        val core = Core("A") { throw YoException.Refused(400u) }
        sessions.begin(core)
        line("A", 1, 2)
        queue.wake()
        until("refused") { "unsent true" in said }
        assertEquals(false, queue.went("2"))
        assertTrue("at rest", rests(core))
    }

    /** In a group it was one member's key: confirmed there, the group's photo goes too; still another's: not told twice. */
    @Test fun aConfirmedKeyLetsTheGroupsPhotosGo() = runBlocking {
        var left = 2
        val core = Core("A") { if (left > 0) throw YoException.Unconfirmed() }
        sessions.begin(core)
        line("A", 1, target = "group:ab")
        queue.wake()
        until("waits") { said.size == 1 }
        left = 1
        queue.confirmed("friend")
        until("asked again") { core.asked.size == 2 }
        delay(200)
        assertEquals("told once", listOf("CONFIRM_NEW_KEY"), said)
        left = 0
        queue.confirmed("other")
        until("went") { queue.went("1") == true && "sent" in said }
        assertEquals(listOf("CONFIRM_NEW_KEY", "sent"), said.filter { !it.startsWith("unsent") })
    }

    /** The first account's photo ends after it is signed out and the next one in: nothing of it is told to that one. */
    @Test fun anAccountChangedDuringASendIsToldNothingOfIt() = runBlocking {
        for (end in listOf(YoException.Closed(), YoException.Network("gone"), YoException.Unconfirmed())) {
            val (sending, over) = CountDownLatch(1) to CountDownLatch(1)
            sessions.begin(Core("A") { sending.countDown(); over.await(); throw end })
            line("A", 1)
            queue.wake()
            sending.await()
            // As `Repository.signOut`: the session first, the queue once its turn comes.
            sessions.end()
            sessions.begin(Core("B") { })
            over.countDown()
            delay(300)
            assertNull("$end before the queue is cleared", Problems.text.value)
            queue.clear(); kept.all.clear()
            delay(100)
            assertNull("$end after", Problems.text.value)
            assertEquals("$end", emptyList<String>(), said)
        }
    }

    @Test fun whatWaitsIsNoFailure() {
        assertEquals(true, waitOf(YoException.Held())?.queued)
        assertEquals(true, waitOf(YoException.Outdated())?.queued)
        assertEquals("never queued", false, waitOf(YoException.Unconfirmed())?.queued)
        for (failed in listOf(YoException.Blocked(), YoException.Replaced(), YoException.Network("gone"), java.io.IOException())) {
            assertNull("$failed", waitOf(failed))
        }
    }
}
