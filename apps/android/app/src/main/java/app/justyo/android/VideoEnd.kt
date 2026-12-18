package app.justyo.android

import androidx.camera.video.VideoRecordEvent.Finalize

/** How a recording ended (Camera.startVideo), as iOS's `Recorded`. */
enum class VideoEnd {
    FILE,
    /** Nothing captured: let go before the first frame, or before the recorder was ready. Not a failure. */
    EMPTY,
    FAILED;

    companion object {
        /** From CameraX's Finalize event: [hasError] and its error code. */
        fun of(hasError: Boolean, error: Int): VideoEnd = when {
            // At the longest length the file is whole.
            !hasError || error == Finalize.ERROR_DURATION_LIMIT_REACHED -> FILE
            // Stopped before CameraX wrote any data: held too briefly.
            error == Finalize.ERROR_NO_VALID_DATA -> EMPTY
            else -> FAILED
        }
    }
}
