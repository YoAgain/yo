package app.justyo.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SeenNoticeTest {
    /** Left while it stands there, a notice begins again on the way back, and is over only once it was seen in full. */
    @Test fun aNoticeRunsOnlyWhileYoIsSeen() = runBlocking {
        val seen = MutableStateFlow(true); val over = CompletableDeferred<Unit>(); var begun = 0
        val notice = launch { showSeen(seen) { begun++; over.await() } }
        suspend fun settle() = repeat(20) { yield() }
        settle(); assertEquals(1, begun)
        seen.value = false; settle()
        over.complete(Unit); settle()
        assertFalse("its time ran out unseen", notice.isCompleted)
        seen.value = true; settle()
        assertEquals("again on the way back", 2, begun)
        assertTrue(notice.isCompleted)
    }
    @Test fun aNoticeMadeBehindTheHomeScreenWaits() = runBlocking {
        val seen = MutableStateFlow(false); var begun = 0
        val notice = launch { showSeen(seen) { begun++ } }
        repeat(20) { yield() }; assertEquals(0, begun)
        seen.value = true; notice.join(); assertEquals(1, begun)
    }
}
