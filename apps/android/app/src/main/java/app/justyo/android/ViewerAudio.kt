package app.justyo.android

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager

/** The audio the viewer takes from other apps, as iOS's `ViewerAudio`: only while a video is heard. */
class ViewerAudio(private val take: () -> Unit, private val release: () -> Unit) {
    private var held = false

    /** What shows now, before it plays: a video heard takes the audio (or keeps it from the one before). */
    fun shows(video: Boolean, soundTrack: Boolean, muted: Boolean) {
        if (!takes(video, soundTrack, muted)) return giveBack()
        if (!held) { held = true; take() }
    }

    fun giveBack() {
        if (held) { held = false; release() }
    }

    companion object {
        /** A photo, a video without a sound track and a muted one leave music playing (#69). */
        fun takes(video: Boolean, soundTrack: Boolean, muted: Boolean) = video && soundTrack && !muted

        /** Transient, so music goes on by itself after: VideoView's own request is for good, and it stayed stopped. */
        fun of(context: Context): ViewerAudio {
            val manager = context.getSystemService(AudioManager::class.java)
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                .build()
            return ViewerAudio({ manager.requestAudioFocus(request) }, { manager.abandonAudioFocusRequest(request) })
        }
    }
}
