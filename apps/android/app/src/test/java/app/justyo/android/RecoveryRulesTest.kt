package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RecoveryRulesTest {
    @Test fun onlyTheHubsWordThatThereIsNoneGoesWithoutAsking() {
        assertNull(RecoveryRules.question(false))
        assertEquals(true, RecoveryRules.question(true)?.sure)
        assertEquals(false, RecoveryRules.question(null)?.sure)
    }

    @Test fun aRefusedFirstBackupAsksAndAFailedOneIsNotSaved() {
        assertEquals(true, RecoveryRules.refused(409)?.sure)
        assertEquals(false, RecoveryRules.refused(405)?.sure)
        assertNull(RecoveryRules.refused(503))
    }

    @Test fun anAccountWhoseVaultIsNotHereYetKeepsNoRawKey() {
        assertTrue(RecoveryRules.waitsForVault(inVault = true, secured = false, keyHere = false))
        assertTrue(RecoveryRules.waitsForVault(inVault = true, secured = true, keyHere = true))
        assertFalse("no vault before a key is saved", RecoveryRules.waitsForVault(inVault = true, secured = true, keyHere = false))
        assertFalse(RecoveryRules.waitsForVault(inVault = false, secured = false, keyHere = false))
    }

    @Test fun aKeyNobodySawIsNotOneToSaveAtTheNextStart() {
        assertFalse(RecoveryRules.staged(passkey = true, secured = false))
        assertTrue("replaces the backup the passkey opens", RecoveryRules.staged(passkey = true, secured = true))
        assertTrue(RecoveryRules.staged(passkey = false, secured = false))
    }

    @Test fun aSaveWhoseEndIsUnknownIsTakenOverOnlyIfTheHubHasIt() {
        for (status in listOf(400, 405, 409, 429)) assertTrue("$status", RecoveryRules.surelyNotThere(status))
        for (status in listOf(408, 500, 503)) assertFalse("$status", RecoveryRules.surelyNotThere(status))
        assertFalse("a key nobody saw", RecoveryRules.rescued(mayBeHeld = false, there = false))
        assertTrue(RecoveryRules.rescued(mayBeHeld = false, there = true))
        assertTrue("shared before", RecoveryRules.rescued(mayBeHeld = true, there = false))
    }

    @Test fun thePasskeysSheetIsNoLeavingOfTheKeysScreen() {
        val screen = RecoveryScreenTurn()
        val step = screen.Step()
        screen.left()
        assertFalse(step.goesOn)
        step.asked()
        assertTrue("the new key is shown", step.goesOn)
        screen.left()
        assertFalse("left after it", step.goesOn)
        val next = screen.Step()
        screen.close()
        next.asked()
        assertFalse("the screen is gone", next.goesOn)
    }
}
