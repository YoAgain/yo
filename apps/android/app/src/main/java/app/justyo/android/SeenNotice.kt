package app.justyo.android

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.transformLatest

/** [show] runs a notice's few seconds, only while Yo is on the screen ([seen]): left before they are over, it stands there
 *  in full again on the way back. "Video too long" ran out behind the home screen, and nobody was told that it did not go
 *  (issue #75). */
@OptIn(ExperimentalCoroutinesApi::class)
internal suspend fun showSeen(seen: Flow<Boolean>, show: suspend () -> Unit) {
    seen.distinctUntilChanged().transformLatest { if (it) { show(); emit(Unit) } }.first()
}
