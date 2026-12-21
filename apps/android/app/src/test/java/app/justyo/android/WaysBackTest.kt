package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test
import uniffi.yo.YoBackupStatus
import uniffi.yo.YoVaultDoor

/** The ways back on the Devices page: another device's cloud copy is not this phone's. */
class WaysBackTest {
    private fun ways(used: Boolean?, backedUp: Boolean = false, own: Boolean = false, google: Boolean = true) = WaysBack(
        listOfNotNull(used?.let { YoVaultDoor(3u, byteArrayOf(1), 0u, it, null, null) }),
        YoBackupStatus.SAFE, passkeys = true, backedUp = backedUp, ownDoor = own, google = google).let { it.googleBackup to it.cloudBackup }

    @Test fun anIPhonesKeychainIsNotThisPhonesGoogleBackup() {
        assertEquals(R.string.ways_off to R.string.ways_not_confirmed, ways(used = false))
        assertEquals(R.string.ways_off to R.string.ways_used, ways(used = true))
    }

    /** The vault's first phone makes the door; without a screen lock it is backed up nowhere. */
    @Test fun thisPhonesOwnIsNeverAnothers() {
        assertEquals(R.string.ways_off to null, ways(used = false, own = true))
        assertEquals(R.string.ways_on to null, ways(used = false, own = true, backedUp = true))
        assertEquals(R.string.ways_off to null, ways(used = null))
    }

    @Test fun fDroidHasNoGoogleBackup() {
        assertEquals(null to R.string.ways_used, ways(used = true, google = false))
        assertEquals(null to null, ways(used = false, own = true, google = false))
    }

    /** Another device renewed the vault's door: the copy here opens nothing once the account key no longer does. */
    @Test fun aCopyWithAnOldDoorIsNoWayBack() {
        assertEquals(false, ownCopyOpens(backedUp = true, ownDoor = false, enforced = true))
        assertEquals(true, ownCopyOpens(backedUp = true, ownDoor = true, enforced = true))
        assertEquals("the account key still opens it", true, ownCopyOpens(backedUp = true, ownDoor = false, enforced = false))
        assertEquals(false, ownCopyOpens(backedUp = false, ownDoor = true, enforced = true))
    }
}
