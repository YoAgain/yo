package app.justyo.android

import android.media.MediaMetadataRetriever

/** Why a picked or shared video is left out, in the banner's words (the core's). As iOS's `VideoRefusal`. */
internal enum class VideoRefusal {
    /** It could not be opened: a format this phone cannot read, or a damaged file. */
    UNREADABLE,
    /** Longer than a Yo's. */
    TOO_LONG;

    fun text(): String = copy(uniffi.yo.ProductText.VIDEO_TOO_LONG) + " · " + uniffi.yo.productVideoLimitLabel()
}

/** A video left out; its message is the banner's words. */
internal class VideoRefused(val why: VideoRefusal, cause: Throwable? = null) : IllegalArgumentException(cause) {
    override val message: String get() = why.text()
}

internal class VideoFacts(val lengthMs: Long, val width: Int, val height: Int, val rotation: Int?)

/** A video's length and size before it is made into a Yo's: [open] gives the file to the retriever (which throws for
 *  one it cannot open), [read] its metadata. Not opened, or no picture in it: [VideoRefusal.UNREADABLE]; longer than
 *  [maxInputMs]: [VideoRefusal.TOO_LONG]. */
internal fun videoFacts(maxInputMs: Long, open: () -> Unit, read: (Int) -> String?): VideoFacts {
    open()
    val lengthMs = read(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
    if (lengthMs > maxInputMs) throw VideoRefused(VideoRefusal.TOO_LONG)
    val width = checkNotNull(read(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)).toInt()
    val height = checkNotNull(read(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)).toInt()
    return VideoFacts(lengthMs, width, height, read(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toInt())
}
