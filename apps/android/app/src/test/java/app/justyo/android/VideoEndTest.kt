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

    /** Held during the undo time of a photo taken before: the bar keeps that photo's ring, it still goes. */
    @Test fun canceledOnlyWithNothingElseOnItsWay() {
        val undo = mapOf("lina" to UndoStack(1, 2000, 2000))
        assertEquals("a photo under its undo ring", true, waitsFor("lina", undo, emptyList()))
        assertEquals("a photo going out", true, waitsFor("lina", emptyMap(), listOf("lina")))
        assertEquals("only another friend's", false, waitsFor("mia", undo, listOf("lina")))
    }

    @Test fun anythingElseFailed() {
        for (error in listOf(Finalize.ERROR_UNKNOWN, Finalize.ERROR_ENCODING_FAILED, Finalize.ERROR_INSUFFICIENT_STORAGE,
                Finalize.ERROR_RECORDER_ERROR, Finalize.ERROR_INVALID_OUTPUT_OPTIONS))
            assertEquals("error $error", VideoEnd.FAILED, VideoEnd.of(true, error))
    }
}
