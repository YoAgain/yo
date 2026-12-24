package app.justyo.android

import uniffi.oy.SyncedItem

/** Why Google's cloud gets no copy of the account item: no screen lock, else Google's device backup is off. */
enum class CloudMissing { SCREEN_LOCK, DEVICE_BACKUP }

internal object SyncedAccountRules {
    const val KEY = "yo.account"

    /** Google's cloud copy when the person wants it and only with end-to-end encryption assured; never a plain one. */
    fun toCloud(wanted: Boolean, endToEnd: Boolean) = wanted && endToEnd

    /**
     * What goes into the item now; null: nothing, and there is no backup. [door]: with the vault's current door; [raw]:
     * with the account key, as long as this device knows of no vault ([inVault], also while the hub has not said
     * yet, or a door is there or may be: [storedIsDoor]). What stays is written again only to leave Google's cloud
     * (not [wanted]).
     */
    fun toWrite(raw: SyncedItem, door: SyncedItem?, stored: SyncedItem?, storedIsDoor: Boolean, inVault: Boolean,
                wanted: Boolean): SyncedItem? = door ?: raw.takeUnless { inVault || storedIsDoor } ?: stored.takeUnless { wanted }

    /** The doors this phone has to offer the vault: the one [kept] here, and unless that opens it the Google item's
     *  ([stored], which throws when it could not be read: then there is no knowing, and no door is made). */
    fun doors(kept: ByteArray?, keptOpens: Boolean, stored: () -> ByteArray?): List<ByteArray> =
        listOfNotNull(kept, if (keptOpens) null else stored())

    /** The automatic sign-in from an item: not signed out, not replaced on this phone, nothing left unmarked. */
    fun signsIn(item: SyncedItem?, left: ByteArray?, unmarked: Boolean): Boolean =
        item != null && item.signedOut != true && !unmarked && !(left != null && left.contentEquals(item.userId))
}
