package app.justyo.android

import android.media.MediaMetadataRetriever.METADATA_KEY_DURATION
import android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT
import android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION
import android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH
import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test

class VideoRefusalTest {
    private val limit = 10_000L
    private fun metadata(vararg pairs: Pair<Int, String>): (Int) -> String? = mapOf(*pairs)::get
    private val video = metadata(METADATA_KEY_DURATION to "8000", METADATA_KEY_VIDEO_WIDTH to "1920",
        METADATA_KEY_VIDEO_HEIGHT to "1080", METADATA_KEY_VIDEO_ROTATION to "90")

    private fun refusal(open: () -> Unit = {}, read: (Int) -> String?): VideoRefusal? = try {
        videoFacts(limit, open, read); null
    } catch (e: VideoRefused) {
        e.why
    } catch (e: Exception) {
        fail("a video left out says why, never the system's words: $e"); null
    }

    @Test fun aVideoThisPhoneCannotOpenIsUnreadable() {
        // MediaMetadataRetriever.setDataSource for a format it cannot read or a damaged file.
        assertEquals(VideoRefusal.UNREADABLE, refusal(open = { throw IllegalArgumentException("setDataSource failed: status = 0x80000000") }, read = video))
        assertEquals(VideoRefusal.UNREADABLE, refusal(open = { throw RuntimeException("setDataSource failed: status = 0xFFFFFFEA") }, read = video))
    }

    @Test fun aVideoWithoutAPictureIsUnreadable() {
        assertEquals(VideoRefusal.UNREADABLE, refusal(read = metadata(METADATA_KEY_DURATION to "8000")))
        assertEquals(VideoRefusal.UNREADABLE, refusal(read = metadata(METADATA_KEY_DURATION to "8000",
            METADATA_KEY_VIDEO_WIDTH to "x", METADATA_KEY_VIDEO_HEIGHT to "1080")))
        assertEquals(VideoRefusal.UNREADABLE, refusal(read = metadata(METADATA_KEY_DURATION to "8000",
            METADATA_KEY_VIDEO_WIDTH to "0", METADATA_KEY_VIDEO_HEIGHT to "1080")))
        // Never "too long": cut to ten seconds it still would not open.
        assertEquals(VideoRefusal.UNREADABLE, refusal(read = metadata(METADATA_KEY_DURATION to "60000")))
    }

    @Test fun onlyALongerVideoIsTooLong() {
        assertEquals(VideoRefusal.TOO_LONG, refusal(read = metadata(METADATA_KEY_DURATION to "10001",
            METADATA_KEY_VIDEO_WIDTH to "1920", METADATA_KEY_VIDEO_HEIGHT to "1080")))
        assertEquals(null, refusal(read = video))
        assertEquals(VideoFacts(width = 1920, height = 1080, lengthMs = 8000L, rotation = 90), videoFacts(limit, {}, video))
        // No rotation, or one not a number: none.
        assertEquals(null, videoFacts(limit, {}, metadata(METADATA_KEY_VIDEO_WIDTH to "640", METADATA_KEY_VIDEO_HEIGHT to "480",
            METADATA_KEY_VIDEO_ROTATION to "?")).rotation)
    }
}
