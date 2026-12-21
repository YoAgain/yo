package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ViewerAudioTest {
    private val calls = mutableListOf<String>()
    private val audio = ViewerAudio({ calls += "take" }, { calls += "give back" })

    @Test fun onlyAVideoHeardTakesTheAudio() {
        assertTrue(ViewerAudio.takes(video = true, soundTrack = true, muted = false))
        assertFalse("photo", ViewerAudio.takes(video = false, soundTrack = false, muted = false))
        assertFalse("no sound track", ViewerAudio.takes(video = true, soundTrack = false, muted = false))
        assertFalse("muted", ViewerAudio.takes(video = true, soundTrack = true, muted = true))
    }

    /** Photos never touch what other apps play (#69). */
    @Test fun photosLeaveMusicAlone() {
        repeat(3) { audio.shows(video = false, soundTrack = false, muted = false) }
        audio.giveBack()
        assertEquals(emptyList<String>(), calls)
    }

    @Test fun aVideoGivesItBackAtTheNextPhoto() {
        audio.shows(video = true, soundTrack = true, muted = false)
        audio.shows(video = false, soundTrack = false, muted = false)
        audio.giveBack()
        assertEquals(listOf("take", "give back"), calls)
    }

    /** Two in a row: the music does not start for the moment between them. */
    @Test fun videosInARowKeepIt() {
        repeat(2) { audio.shows(video = true, soundTrack = true, muted = false) }
        audio.giveBack()
        assertEquals(listOf("take", "give back"), calls)
    }

    @Test fun aMutedVideoTakesItOnceUnmuted() {
        audio.shows(video = true, soundTrack = true, muted = true)
        assertEquals(emptyList<String>(), calls)
        audio.shows(video = true, soundTrack = true, muted = false)
        assertEquals(listOf("take"), calls)
    }
}
