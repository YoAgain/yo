package app.justyo.android

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.YoException

/** The upkeep as Yo opens is no action of the person's: no "No Connection" for it. */
class UnaskedTest {
    private fun told(e: Exception) = runBlocking { runCatching { unasked { throw e } }.exceptionOrNull() }

    @Test fun whatTheHubDidNotDoNowIsNotTold() {
        assertNull(told(YoException.Network("no answer")))
        assertNull(told(YoException.Refused(503u)))
    }
    @Test fun anotherPhoneAClosedClientAndTheEndAreToldOn() {
        for (e in listOf(YoException.Replaced(), YoException.Closed(), kotlinx.coroutines.CancellationException())) assertSame(e, told(e))
    }
}
