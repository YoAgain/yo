package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test
import java.io.IOException

/** A Yo that went never becomes "Not Sent" through what comes after it (and is then sent twice). */
class SendOnceTest {
    private fun steps(send: () -> Unit = {}, went: () -> Unit = {}): List<String> {
        val steps = mutableListOf<String>()
        runBlocking { sendOnce({ send() }, { steps += "not sent" }, { steps += "sent"; went() }, { steps += "after: ${it.message}" }) }
        return steps
    }

    @Test fun aFullPhoneAfterTheSendIsNotUnsent() =
        assertEquals(listOf("sent", "after: ENOSPC"), steps(went = { throw IOException("ENOSPC") }))

    @Test fun aSendThatFailedIsNotSent() = assertEquals(listOf("not sent"), steps(send = { throw IOException("offline") }))

    @Test fun oneThatWentIsSent() = assertEquals(listOf("sent"), steps())

    @Test fun aStopIsNoFailure() {
        assertThrows(CancellationException::class.java) { steps(went = { throw CancellationException() }) }
    }
}
