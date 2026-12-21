package app.justyo.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.YoException

/** What an action's error still means once it comes: whose account it was. */
class AccountBeforeTest {
    @Test fun anErrorOfTheAccountBeforeIsNotTheNextOnes() {
        for (error in listOf(YoException.Replaced(), YoException.Closed(), YoException.Network("offline"), IllegalStateException("Check failed."))) {
            assertTrue("signed out, or another account since: $error", ofAccountBefore(error, began = 1, now = 2))
            assertFalse("the account it began in: $error", ofAccountBefore(error, began = 2, now = 2))
            assertFalse("a sign-in's own: $error", ofAccountBefore(error, began = null, now = 2))
        }
        assertFalse("this phone could not write", ofAccountBefore(java.io.IOException("ENOSPC"), began = 1, now = 2))
    }
}
