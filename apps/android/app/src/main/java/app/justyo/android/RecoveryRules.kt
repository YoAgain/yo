package app.justyo.android

import androidx.lifecycle.Lifecycle
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/** Saving could put a recovery key in another's place: asked first. `sure`: the hub said there is one. */
internal class RecoveryReplaces(val sure: Boolean) : Exception()

/** A recovery key is stored without asking only on the hub's word of just now that there is no other. */
internal object RecoveryRules {
    /** `hasBackup`: null when the hub does not say. */
    fun question(hasBackup: Boolean?): RecoveryReplaces? = if (hasBackup == false) null else RecoveryReplaces(hasBackup == true)

    /** The hub's refusal of a first backup: another was made meanwhile, or it does not know the request; else null. */
    fun refused(status: Int): RecoveryReplaces? = when (status) {
        409 -> RecoveryReplaces(sure = true)
        404, 405 -> RecoveryReplaces(sure = false)
        else -> null
    }

    /**
     * The account is in a vault (or about to be) that is not on this phone yet: no key is kept or sent the way of before.
     * But where only the passkey opens the backup, no vault is made until a key was saved that way (`vaultStepOnline`).
     */
    fun waitsForVault(inVault: Boolean, secured: Boolean, keyHere: Boolean): Boolean = inVault && !(secured && !keyHere)

    /** Kept here before the save, to be found again if its answer is lost. Not a key that goes in unseen beneath an
     *  account's first passkey: the next start would save it by itself. */
    fun staged(passkey: Boolean, secured: Boolean): Boolean = !passkey || secured

    /** Refused by the hub itself: nothing was stored. Anything else (no answer, 5xx, 408) leaves it unknown. */
    fun surelyNotThere(status: Int): Boolean = status in 400..499 && status != 408

    /** At the start: a key someone may hold is saved; one nobody has seen is taken over only if the hub has it already. */
    fun rescued(mayBeHeld: Boolean, there: Boolean): Boolean = mayBeHeld || there

    /** Whether the recovery key is on, the same on every screen: with the vault its own note, which the account's devices
     *  share ([confirmed]), else what this phone knows. */
    fun keyOn(vault: Boolean, confirmed: Boolean, secured: Boolean, saved: Boolean): Boolean =
        if (vault) confirmed else secured && saved

    /** The red dot "secure your account": the platform's own copy ([cloud]) opens nothing and the person has no way back
     *  of their [own]. Not known yet ([cloud] null) is no "no": no dot flashes at the start or as an account begins. */
    fun needsWayBack(cloud: Boolean?, own: Boolean): Boolean = cloud == false && !own

    /** Whether the vault has a recovery key ([door]) that nobody said they have: told beside its switch, which is off. */
    fun keyNotConfirmed(vault: Boolean, door: Boolean, on: Boolean): Boolean = vault && door && !on

    /**
     * Whether the vault's note that the person has the key is made up for: only for the one saved on its screen here
     * ([noted], its door), whose note did not get there. That a key came with the vault says nothing: `recoverySaved` was
     * true from the start before 1.1, and on every phone signed in without seeing a key. The person types such a one
     * (`confirmRecoveryKey`).
     */
    fun confirms(confirmed: Boolean, door: ByteArray, noted: ByteArray?): Boolean =
        !confirmed && noted?.contentEquals(door) == true

    /** Whether to ask for a passkey the account has already before one is made, which may take its place. Only where
     *  there surely is none (`noPasskeyBefore`, or it was asked: [settled]) nothing is asked. */
    fun asksForPasskey(toConfirm: Boolean, settled: Boolean): Boolean = toConfirm || !settled

    /** Whether the account surely had no passkey before its vault: it began here without one ([none]) and this phone moved
     *  it ([moved]) as its only device ([devices]; null: not known). Another device may have made one. */
    fun noPasskeyBefore(none: Boolean, moved: Boolean, devices: Int?): Boolean = none && moved && devices == 1
}

/** The key's screen as its steps see it: left (paused) or gone, nothing is shown or handed over any more. */
internal class RecoveryScreenTurn {
    private var turn = 0
    private var gone = false
    fun left() { turn++ }
    fun close() { gone = true }

    inner class Step {
        private var began = turn
        /** The passkey was asked in between, whose sheet paused the screen itself: that was no leaving. */
        fun asked() { began = turn }
        val goesOn: Boolean get() = !gone && began == turn
        /** Whether the key may show now: the screen is in front again (as iOS `stillHere`). Left out of the password manager,
         *  no pause tells it, and the key would stand in the recent apps. */
        suspend fun inFront(screen: Flow<Lifecycle.State>, ms: Long = 5_000): Boolean =
            withTimeoutOrNull(ms) { screen.first { it == Lifecycle.State.RESUMED || !goesOn } } == Lifecycle.State.RESUMED && goesOn
    }
}
