package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test
import uniffi.yo.YoBackupStatus
import uniffi.yo.YoVaultDoor

/** The ways back on Security: another device's cloud copy is not this phone's. */
class WaysBackTest {
    private fun cloud(used: Boolean?, own: Boolean = false) = WaysBack(
        listOfNotNull(used?.let { YoVaultDoor(3u, byteArrayOf(1), 0u, it, null, null) }),
        YoBackupStatus.SAFE, passkeys = true, ownDoor = own).cloudBackup

    @Test fun anIPhonesKeychainIsNotThisPhonesGoogleBackup() {
        assertEquals(R.string.ways_not_confirmed, cloud(used = false))
        assertEquals(R.string.ways_used, cloud(used = true))
    }

    /** The vault's first phone makes the door; without a screen lock it is backed up nowhere. */
    @Test fun thisPhonesOwnIsNeverAnothers() {
        assertEquals(null, cloud(used = false, own = true))
        assertEquals(null, cloud(used = null))
    }

    /** Another device renewed the vault's door: the copy here opens nothing once the account key no longer does. */
    @Test fun aCopyWithAnOldDoorIsNoWayBack() {
        assertEquals(false, ownCopyOpens(backedUp = true, ownDoor = false, enforced = true))
        assertEquals(true, ownCopyOpens(backedUp = true, ownDoor = true, enforced = true))
        assertEquals("the account key still opens it", true, ownCopyOpens(backedUp = true, ownDoor = false, enforced = false))
        assertEquals(false, ownCopyOpens(backedUp = false, ownDoor = true, enforced = true))
    }
}
