package app.justyo.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.YoException

/** What an action's error still means once it comes: whose account it was. */
class AccountBeforeTest {
    @Test fun anErrorOfTheAccountBeforeIsNotTheNextOnes() {
        for (error in listOf(YoException.Replaced(), YoException.Closed(), YoException.Network("offline"), IllegalStateException("Check failed."))) {
            assertTrue("signed out, or another account since: $error", ofAccountBefore(error, over = true))
            assertFalse("the account it began in, or a sign-in's own: $error", ofAccountBefore(error, over = false))
        }
        assertFalse("this phone could not write", ofAccountBefore(java.io.IOException("ENOSPC"), over = true))
    }
}
