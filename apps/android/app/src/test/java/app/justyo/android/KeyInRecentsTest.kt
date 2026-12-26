package app.justyo.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test

class KeyInRecentsTest {
    private val said = mutableListOf<Boolean>()
    private val picture = RecentsPicture { said += it }

    /** Yo left with the key on the screen: its picture stays out until Yo is in front again and drawn without it. */
    @Test fun thePictureComesBackOnlyOnceDrawnWithoutTheKey() = runBlocking {
        val drawn = CompletableDeferred<Unit>()
        picture.keyShown()
        assertEquals(listOf(false), said)
        val gone = launch(start = CoroutineStart.UNDISPATCHED) { picture.keyGone { drawn.await() } }
        assertEquals(listOf(false), said)
        drawn.complete(Unit); gone.join()
        assertEquals(listOf(false, true), said)
    }

    /** Hidden and shown again at once: the late end of the first does not let the second in. */
    @Test fun aKeyShownAgainMeanwhileStaysOut() = runBlocking {
        val drawn = CompletableDeferred<Unit>()
        picture.keyShown()
        val first = launch(start = CoroutineStart.UNDISPATCHED) { picture.keyGone { drawn.await() } }
        picture.keyShown()
        drawn.complete(Unit); first.join()
        assertEquals(listOf(false), said)
        picture.keyGone {}
        assertEquals(listOf(false, true), said)
    }
}
