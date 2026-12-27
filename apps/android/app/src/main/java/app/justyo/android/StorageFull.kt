package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.yo.ProductProblem
import uniffi.yo.YoException
import uniffi.yo.productProblemOf

/** The hint "Phone Storage Full" begins with the first write that failed for it, not anew with each in the background, and goes
 *  when there is room again (then a full phone later is told again). As iOS's `StorageFullGate`. */
internal class StorageFullGate {
    private var told = false
    private var some = false

    /** A write failed for want of room: true when the hint is to show now. */
    @Synchronized fun failed(): Boolean = (!told).also { told = true; some = false }

    val full: Boolean @Synchronized get() = told

    /** There is room: true when the hint shown is to go. */
    @Synchronized fun written(): Boolean = told.also { told = false }

    /** Little fits again: true once, for what is small to go on; the hint stays. */
    @Synchronized fun little(): Boolean = (told && !some).also { some = true }

    companion object {
        /** No room for the write: the system's ENOSPC ("No space left on device"), also beneath the error thrown, or
         *  the core's database full. */
        fun isFull(error: Throwable): Boolean = generateSequence(error) { it.cause }.take(8).any {
            if (it is YoException) return@any productProblemOf(it) == ProductProblem.STORAGE_FULL
            val message = it.message ?: return@any false
            "ENOSPC" in message || "No space left on device" in message
        }
    }
}

/** For the photos and videos written (MediaQueue), the Yos received and the list (Repository), and the error any action
 *  failed with (Problems.report). */
internal object StorageFull {
    private val gate = StorageFullGate()
    private val scope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.IO)
    private var looking: kotlinx.coroutines.Job? = null
    /** Whether Yo's folder takes a file now, and what goes on once it does again (`Repository`). */
    @Volatile var room: () -> Boolean = { true }
    @Volatile var again: () -> Unit = {}
    /** Whether there is room for a photo or video that found none (`MediaQueue.roomy`); true when none waits for that. */
    @Volatile var roomy: () -> Boolean = { true }
    val now get() = gate.full
    internal var every = 5_000L

    /** The hint shows: it stays while there is no room, and what waited for that goes by itself then, with no write of
     *  its own to begin it. */
    @Synchronized fun look() {
        gate.failed()
        if (looking?.isActive == true) return
        looking = scope.launch {
            while (gate.full) { delay(every); written() }
        }
    }

    /** True when [error] was the phone's storage full: then the hint shows (once), not another banner. What the person
     *  did says so each time ([Problems.report]). */
    fun failed(error: Throwable): Boolean {
        // SQLite does not always say that it was the room (`Io/4618`): its folder is asked.
        if (!StorageFullGate.isFull(error) && !(error is YoException && storageInTheWay(error) && !room())) return false
        if (gate.failed()) Problems.report(ProductProblem.STORAGE_FULL)
        return true
    }

    fun written() {
        // One small write may still fit on a full phone.
        if (!gate.full || !room()) return
        if (!roomy()) { if (gate.little()) again(); return }
        if (!gate.written()) return
        Problems.resolve(ProductProblem.STORAGE_FULL)
        again()
    }
}

/** A little room held for small files, the Yos that wait ([UnsentYos]) and [ReportsOff]: once the phone is full,
 *  each of these writes gets a slice of it, so they outlast the process. Only for those: a database (WorkManager's, the
 *  core's) takes what it wants, when it wants, and one start with a full phone would use it up. Taken by others first: the write fails as without it. */
internal class Reserve(private val file: java.io.File) {
    fun fill() {
        try {
            file.parentFile?.mkdirs()
            java.io.RandomAccessFile(file, "rw").use {
                val length = it.length()
                if (length >= SIZE) return
                it.seek(length); it.write(ByteArray((SIZE - length).toInt())); it.fd.sync()
            }
        } catch (_: java.io.IOException) {} // as much as fitted
    }
    /** False: nothing is left. */
    fun give(): Boolean = try {
        java.io.RandomAccessFile(file, "rw").use {
            val length = it.length()
            if (length > 0) { it.setLength((length - SLICE).coerceAtLeast(0)); it.fd.sync() }
            length > 0
        }
    } catch (_: java.io.IOException) { false }

    companion object { const val SIZE = 256L shl 10; const val SLICE = 16L shl 10 }
}
/** [work], and once more with a slice of it when there was no room. */
internal fun Reserve?.write(work: () -> Unit) = try { work() } catch (e: Exception) {
    if (this == null || !StorageFullGate.isFull(e) || !give()) throw e
    work()
}

/** Whether this folder still takes a small file, asked with one: SQLite's error does not always say that it was the room. */
internal fun java.io.File.hasRoom(): Boolean {
    val file = java.io.File(this, ".room")
    return try { file.outputStream().use { it.write(ByteArray(128 shl 10)); it.fd.sync() }; true }
    catch (e: java.io.IOException) { !StorageFullGate.isFull(e) }
    finally { file.delete() }
}

/** Whether only this phone's storage is in the way (full, a file held or locked, an I/O error): what is saved is as it was,
 *  so nothing of it goes and nobody is signed in anew for this, however long it lasts. The core tells its own errors
 *  apart: a damaged state is none of these. */
internal fun storageInTheWay(error: Throwable): Boolean = when (error) {
    is YoException -> uniffi.yo.storageInTheWay(error)
    else -> error is java.io.IOException || StorageFullGate.isFull(error)
}

/** Whether WorkManager failed for its storage alone (`SQLITE_FULL`, an I/O error, its file not opened or locked), not for a
 *  damaged database or a fault of its own. */
internal fun workStorageInTheWay(error: Throwable): Boolean =
    generateSequence(error) { it.cause }.take(8).any { workStorageInTheWay(it.javaClass) }
internal fun workStorageInTheWay(kind: Class<out Throwable>): Boolean =
    android.database.sqlite.SQLiteException::class.java.isAssignableFrom(kind) &&
        kind != android.database.sqlite.SQLiteDatabaseCorruptException::class.java &&
        kind != android.database.sqlite.SQLiteConstraintException::class.java

/** [open] until it goes through, again and again while only the storage is in the way ([storageInTheWay]); each time
 *  [waits] says so first. Soon again each time: a try asks the disk alone. Any other failure is the caller's. */
internal suspend fun <T> untilStorage(waits: suspend (Exception) -> Unit, pause: suspend (Long) -> Unit = ::delay, open: suspend () -> T): T {
    var next = 1_000L
    while (true) {
        try { return open() } catch (e: Exception) {
            if (e is CancellationException || !storageInTheWay(e)) throw e
            waits(e)
        }
        pause(next); next = (next * 2).coerceAtMost(5_000L)
    }
}

/** A received photo or video, then its preview. Without the media nothing after this runs (it is fetched again, never
 *  acknowledged); without the preview the bar shows none, and [previewFailed] hears why. */
internal fun keepReceived(media: () -> Unit, preview: (() -> Unit)?, previewFailed: (Exception) -> Unit) {
    media()
    try { preview?.invoke() } catch (e: Exception) { previewFailed(e) }
}
