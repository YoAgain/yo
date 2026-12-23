package app.justyo.android

import java.security.cert.CertPathValidatorException
import java.security.cert.CertificateException
import java.security.cert.CertificateExpiredException
import java.security.cert.CertificateNotYetValidException
import javax.net.ssl.SSLHandshakeException
import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.*

/** A phone whose clock is off says so ("Check Your Phone's Date & Time"), not "Offline", and keeps saying it. */
class WrongClockTest {
    private fun handshake(cause: Throwable) = SSLHandshakeException("Chain validation failed").apply {
        initCause(CertificateException(cause))
    }

    @Test fun certificateDatesAreTheClock() {
        assertTrue(refusedForDates(handshake(CertPathValidatorException("timestamp check failed", CertificateExpiredException()))))
        assertTrue(refusedForDates(handshake(CertificateNotYetValidException())))
        assertTrue(refusedForDates(handshake(CertPathValidatorException("timestamp check failed", null, null, -1,
            CertPathValidatorException.BasicReason.NOT_YET_VALID))))
        assertFalse(refusedForDates(handshake(CertPathValidatorException("Trust anchor for certification path not found."))))
        assertFalse(refusedForDates(java.net.UnknownHostException("dev.justyo.app")))
    }

    @Test fun aWrongClockStaysUntilTheHubAnswers() {
        assertTrue(Problems.standing(ProductProblem.WRONG_CLOCK))
        assertTrue(Problems.standing(ProductProblem.NO_CONNECTION))
        assertFalse(Problems.standing(ProductProblem.FAILED))
    }

    /** Why a Yo waits, over that it waits; and what is this phone's own. */
    @Test fun theBannerSaysWhatThePersonCanSetRight() {
        for (own in listOf(ProductProblem.WRONG_CLOCK, ProductProblem.STORAGE_FULL)) {
            Problems.clear()
            var retried = 0
            Problems.report(own, stays = true) { retried++ }
            Problems.report(ProductProblem.WAITING) { retried += 10 }
            assertEquals(productProblemText(own, Words), Problems.text.value)
            assertTrue(Problems.retry()); assertEquals(1, retried)
            Problems.report(ProductProblem.NOT_SENT)
            assertEquals(productProblemText(ProductProblem.NOT_SENT, Words), Problems.text.value)
            Problems.resolve(ProductProblem.NOT_SENT); Problems.resolve(own)
            assertEquals(productProblemText(ProductProblem.WAITING, Words), Problems.text.value)
        }
        Problems.clear()
        assertEquals(ProductProblem.WRONG_CLOCK, phoneInTheWay(YoException.Clock()))
        assertEquals(ProductProblem.STORAGE_FULL, phoneInTheWay(YoException.Save("Full")))
        assertNull(phoneInTheWay(YoException.Save("Io/1")))
        assertNull(phoneInTheWay(YoException.Network("x")))
    }
}
