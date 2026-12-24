package app.justyo.android

import androidx.work.NetworkType
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test
import uniffi.yo.YoException

/** The hourly check runs where the phone's maker takes the network from an app in the background (#21). */
class HourlyCheckTest {
    private fun steps(online: Boolean, fetch: () -> Unit = {}): List<String> {
        val steps = mutableListOf<String>()
        runBlocking { YoWork.check({ steps += "look" }, online, { steps += "fetch"; fetch() }, { steps += "later" }) }
        return steps
    }

    /** With one, Android never started it on a Samsung: Yo is frozen there, its network blocked. */
    @Test fun itNeedsNoNetworkToStart() {
        assertEquals(NetworkType.NOT_REQUIRED, YoWork.checkRequest().workSpec.constraints.requiredNetworkType)
        assertEquals(NetworkType.CONNECTED, YoWork.fetchRequest().workSpec.constraints.requiredNetworkType)
    }

    @Test fun itLooksAtThePushAppFirst() {
        assertEquals(listOf("look", "fetch", "look"), steps(online = true))
        assertEquals(listOf("look", "later"), steps(online = false))
    }

    /** The network went meanwhile: later once more, and no failed work that Android repeats. Anything else is one. */
    @Test fun aLostNetworkMeansLater() {
        assertEquals(listOf("look", "fetch", "later"), steps(online = true) { throw YoException.Network("") })
        assertThrows(YoException.Protocol::class.java) { steps(online = true) { throw YoException.Protocol("") } }
    }
}
