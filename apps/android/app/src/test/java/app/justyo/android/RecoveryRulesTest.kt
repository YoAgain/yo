package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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
}
