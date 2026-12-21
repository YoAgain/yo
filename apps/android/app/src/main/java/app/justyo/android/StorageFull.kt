package app.justyo.android

import uniffi.yo.ProductProblem
import uniffi.yo.YoException
import uniffi.yo.productProblemOf

/** The hint "Phone Storage Full" is told once, not at each failed write in the background, and goes when a write went through again
 *  (then a full phone later is told again). As iOS's `StorageFullGate`. */
internal class StorageFullGate {
    private var told = false

    /** A write failed for want of room: true when the hint is to show now. */
    @Synchronized fun failed(): Boolean = (!told).also { told = true }

    /** A write went through: true when the hint shown is to go. */
    @Synchronized fun written(): Boolean = told.also { told = false }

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

    /** True when [error] was the phone's storage full: then the hint shows (once), not another banner. What the person
     *  did says so each time ([Problems.report]). */
    fun failed(error: Throwable): Boolean {
        if (!StorageFullGate.isFull(error)) return false
        if (gate.failed()) Problems.report(ProductProblem.STORAGE_FULL)
        return true
    }

    fun written() {
        if (gate.written()) Problems.resolve(ProductProblem.STORAGE_FULL)
    }
}

/** A received photo or video, then its preview. Without the media nothing after this runs (it is fetched again, never
 *  acknowledged); without the preview the bar shows none, and [previewFailed] hears why. */
internal fun keepReceived(media: () -> Unit, preview: (() -> Unit)?, previewFailed: (Exception) -> Unit) {
    media()
    try { preview?.invoke() } catch (e: Exception) { previewFailed(e) }
}
