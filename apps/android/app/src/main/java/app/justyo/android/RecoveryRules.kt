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
}
