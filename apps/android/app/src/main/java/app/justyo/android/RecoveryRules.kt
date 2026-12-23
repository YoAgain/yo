package app.justyo.android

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
     *  share ([confirmed]; null: not read yet), else what this phone knows. */
    fun keyOn(vault: Boolean, confirmed: Boolean?, secured: Boolean, saved: Boolean): Boolean =
        confirmed?.takeIf { vault } ?: (secured && saved)

    /**
     * Whether the vault's note that the person has the key is made up for: for the one saved on its screen here ([noted],
     * its door), whose note did not get there; and for the one saved before the vault ([savedBefore]), whose door came
     * with it, in the moment a keychain door was made. Any other may be another device's that nobody has seen.
     */
    fun confirms(confirmed: Boolean, door: ByteArray, made: ULong, noted: ByteArray?, savedBefore: Boolean,
        keychains: List<ULong>): Boolean =
        !confirmed && (noted?.contentEquals(door) == true || savedBefore && made in keychains)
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
    }
}
