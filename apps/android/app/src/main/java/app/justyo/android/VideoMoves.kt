package app.justyo.android

import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull

/** So long the viewer waits for a video to move. */
internal const val PLAY_WAIT_MS = 4_000L

/** Whether a video told to play does, by its own [position] (ms). */
internal suspend fun moves(waitMs: Long = PLAY_WAIT_MS, position: () -> Int): Boolean {
    val from = position()
    return withTimeoutOrNull(waitMs) { while (position() <= from) delay(16); true } == true
}
