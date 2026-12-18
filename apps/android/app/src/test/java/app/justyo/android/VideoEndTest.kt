package app.justyo.android

import androidx.camera.video.VideoRecordEvent.Finalize
import org.junit.Assert.assertEquals
import org.junit.Test

class VideoEndTest {
    @Test fun aRecordedVideoIsItsFile() {
        assertEquals(VideoEnd.FILE, VideoEnd.of(false, Finalize.ERROR_NONE))
        // At the longest length CameraX says so with an error, but the file is whole.
        assertEquals(VideoEnd.FILE, VideoEnd.of(true, Finalize.ERROR_DURATION_LIMIT_REACHED))
    }

    @Test fun heldTooBrieflyIsNoFailure() {
        // Stopped before the first frame was written: nothing to send, the bar says "Canceled".
        assertEquals(VideoEnd.EMPTY, VideoEnd.of(true, Finalize.ERROR_NO_VALID_DATA))
    }

    @Test fun anythingElseFailed() {
        for (error in listOf(Finalize.ERROR_UNKNOWN, Finalize.ERROR_ENCODING_FAILED, Finalize.ERROR_INSUFFICIENT_STORAGE,
                Finalize.ERROR_RECORDER_ERROR, Finalize.ERROR_INVALID_OUTPUT_OPTIONS))
            assertEquals("error $error", VideoEnd.FAILED, VideoEnd.of(true, error))
    }
}
