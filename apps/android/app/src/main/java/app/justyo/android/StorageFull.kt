package app.justyo.android

/** The phone's storage full as a photo or video is written (MediaQueue), as iOS's `StorageFullGate`. */
internal class StorageFullGate {
    fun failed(): Boolean = true
    fun written(): Boolean = false

    companion object {
        fun isFull(error: Throwable): Boolean = false
    }
}
