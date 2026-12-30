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

    private fun door(kind: Int, confirmed: Boolean = false) = uniffi.yo.YoVaultDoor(kind.toUByte(), byteArrayOf(kind.toByte()), 5u, confirmed, null, null)

    /** Whatever this phone said before: 1.0.3 has `recoverySaved` true from the start, and 1.1.0-RC1 on every linked or
     *  restored phone. */
    @Test fun theRecoveryKeyIsOnOnlyAsTheVaultNotesIt() {
        val before = AppState(secured = true, recoverySaved = true)
        assertTrue("no vault", before.recoveryKeyOn)
        val moved = before.showing(true, listOf(door(1), door(3)))
        assertFalse("moved, not confirmed", moved.recoveryKeyOn)
        assertFalse(moved.hasOwnWay)
        val confirmed = moved.showing(true, listOf(door(1, confirmed = true), door(3)))
        assertTrue("confirmed, here or on another device", confirmed.recoveryKeyOn)
        assertFalse("turned off on another device", confirmed.showing(true, listOf(door(1), door(3))).recoveryKeyOn)
        assertFalse("no key at all", confirmed.showing(true, listOf(door(3))).recoveryKeyOn)
        assertFalse("not read yet", AppState(hasVault = true, secured = true, recoverySaved = true).recoveryKeyOn)
        assertTrue("a passkey is enough", moved.showing(true, listOf(door(1), door(2))).hasOwnWay)
        assertTrue("the passkey of before stays known without a vault", before.copy(recoveryPasskey = true).showing(false, emptyList()).recoveryPasskey)
    }

    /** The one rule of the red dot, on the Yo button and in Settings: no way back at all. */
    @Test fun theDotIsOnlyForAnAccountWithNoWayBack() {
        val none = AppState(username = "mia", hasVault = true, cloudOpens = false)
        assertTrue("no way back at all", none.needsWayBack)
        assertFalse("Google's copy is one", none.copy(cloudOpens = true).needsWayBack)
        assertFalse("a passkey is one", none.showing(true, listOf(door(2))).needsWayBack)
        assertFalse("a key the person has is one", none.showing(true, listOf(door(1, confirmed = true))).needsWayBack)
        assertTrue("a key nobody saved is none", none.showing(true, listOf(door(1))).needsWayBack)
        assertFalse("without a vault too", AppState(secured = true, recoverySaved = true, cloudOpens = false).needsWayBack)
        assertFalse("not read yet: no flash at the start", AppState(username = "mia").needsWayBack)
        val before = none.copy(passkeyBefore = true)
        assertFalse("a passkey of before the vault still opens its backup", before.showing(true, listOf(door(3))).needsWayBack)
        assertTrue("its door taken over and then removed", before.showing(true, listOf(door(2))).showing(true, emptyList()).needsWayBack)
        val missing = none.showing(true, listOf(door(2))).copy(googleBackup = true, backedUp = false)
        assertTrue(missing.backupMissing)
        assertFalse("a missing Google copy alone is no dot", missing.needsWayBack)
        assertTrue("turned off by choice, with nothing else", none.copy(googleBackup = false, backedUp = false).needsWayBack)
    }

    /** One dot on the button, for either of two reasons: TalkBack tells which. */
    @Test fun theButtonsDotSaysWhatItIsFor() {
        val quiet = AppState(cloudOpens = true)
        assertEquals(emptyList<Int>(), quiet.dots)
        assertEquals(listOf(R.string.unread_reply), quiet.copy(supportUnread = true).dots)
        assertEquals(listOf(R.string.recovery_needs_attention), quiet.copy(cloudOpens = false).dots)
        assertEquals(listOf(R.string.recovery_needs_attention, R.string.unread_reply), quiet.copy(cloudOpens = false, supportUnread = true).dots)
    }

    @Test fun onlyAKeySavedOnItsScreenHereIsConfirmedByItself() {
        val (door, other) = byteArrayOf(1) to byteArrayOf(2)
        assertFalse("came with the vault", RecoveryRules.confirms(confirmed = false, door = door, noted = null))
        assertTrue(RecoveryRules.confirms(confirmed = false, door = door, noted = door))
        assertFalse("replaced since", RecoveryRules.confirms(confirmed = false, door = door, noted = other))
        assertFalse("nothing to do", RecoveryRules.confirms(confirmed = true, door = door, noted = door))
    }

    @Test fun aKeyInTheVaultNobodyConfirmedIsSaidToBeOne() {
        assertTrue(RecoveryRules.keyNotConfirmed(vault = true, door = true, on = false))
        assertFalse("on", RecoveryRules.keyNotConfirmed(vault = true, door = true, on = true))
        assertFalse("none there", RecoveryRules.keyNotConfirmed(vault = true, door = false, on = false))
        assertFalse("no vault: the switch tells it all", RecoveryRules.keyNotConfirmed(vault = false, door = true, on = false))
    }

    @Test fun aPasskeyIsMadeUnaskedOnlyWhereThereSurelyIsNone() {
        assertTrue("moved by 1.1.0-RC1, which forgot it", RecoveryRules.asksForPasskey(toConfirm = false, settled = false))
        assertTrue(RecoveryRules.asksForPasskey(toConfirm = true, settled = true))
        assertFalse(RecoveryRules.asksForPasskey(toConfirm = false, settled = true))
        assertTrue("began here, moved here, alone", RecoveryRules.noPasskeyBefore(none = true, moved = true, devices = 1))
        assertFalse("another device may have made one", RecoveryRules.noPasskeyBefore(none = true, moved = true, devices = 2))
        assertFalse("not known", RecoveryRules.noPasskeyBefore(none = true, moved = true, devices = null))
        assertFalse("moved by another device", RecoveryRules.noPasskeyBefore(none = true, moved = false, devices = 1))
        assertFalse("began elsewhere", RecoveryRules.noPasskeyBefore(none = false, moved = true, devices = 1))
    }

    /** The password manager gave its answer, but Yo is not in front again: the key stays off the screen. */
    @Test fun theKeyShowsOnlyInFront() = kotlinx.coroutines.runBlocking {
        val state = kotlinx.coroutines.flow.MutableStateFlow(androidx.lifecycle.Lifecycle.State.CREATED)
        val screen = RecoveryScreenTurn()
        val step = screen.Step()
        screen.left(); step.asked()
        assertTrue("nothing tells that it was left", step.goesOn)
        assertFalse("in the recent apps", step.inFront(state, 50))
        state.value = androidx.lifecycle.Lifecycle.State.STARTED
        assertFalse("paused", step.inFront(state, 50))
        state.value = androidx.lifecycle.Lifecycle.State.RESUMED
        assertTrue("back in Yo", step.inFront(state, 50))
        screen.left()
        assertFalse("left since", step.inFront(state, 50))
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
