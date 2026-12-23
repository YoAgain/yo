package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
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

    /** "Only this device" is for the only one there is: not beside others, nor where their number is not known. */
    @Test fun onlyTheOnlyDeviceIsCalledSo() {
        fun nudge(devices: Int?, passkeys: Boolean, status: YoBackupStatus = YoBackupStatus.ONLY_THIS_DEVICE) =
            WaysBack(emptyList(), status, passkeys, devices = devices).nudge
        assertEquals(R.string.ways_only_this, nudge(1, passkeys = true))
        for (devices in listOf(2, 3, null)) {
            assertEquals("$devices", R.string.ways_only_linked, nudge(devices, passkeys = true))
            assertEquals("$devices", R.string.ways_only_linked_key, nudge(devices, passkeys = false))
        }
        assertEquals("a way back", null, nudge(1, passkeys = true, status = YoBackupStatus.SAFE))
    }

    /** Security reads the ways back again with everything they rest on; else a warning stayed, or never came. */
    @Test fun whatTheWaysBackRestOnHasThemReadAgain() {
        fun key(confirmed: Boolean) = YoVaultDoor(1u, byteArrayOf(2), 0u, confirmed, null, null)
        val passkey = YoVaultDoor(2u, byteArrayOf(3), 0u, true, null, null)
        // A device linked, or restored through a door: the key confirmed, none saved here.
        val on = AppState(secured = true, recoverySaved = false).showing(true, listOf(key(true)))
        val off = on.copy(secured = true, recovery = null, recoverySaved = false).showing(true, listOf(key(false)))
        assertNotEquals("turned off here", on.waysKey, off.waysKey)
        assertNotEquals("typed", off.waysKey, off.showing(true, listOf(key(true))).waysKey)
        assertNotEquals("a passkey from another device", off.waysKey, off.showing(true, listOf(key(false), passkey)).waysKey)
        assertNotEquals("the vault made meanwhile", off.showing(false, emptyList()).waysKey, off.waysKey)
        assertNotEquals("a device more", off.waysKey, off.copy(deviceAdded = true).waysKey)
        assertNotEquals("its own cloud copy", off.copy(backedUp = true).waysKey, off.copy(backedUp = false).waysKey)
        assertEquals("nothing of theirs", off.waysKey, off.copy(busy = true, sent = 5).waysKey)
    }

    /** Another device renewed the vault's door: the copy here opens nothing once the account key no longer does. */
    @Test fun aCopyWithAnOldDoorIsNoWayBack() {
        assertEquals(false, ownCopyOpens(backedUp = true, ownDoor = false, enforced = true))
        assertEquals(true, ownCopyOpens(backedUp = true, ownDoor = true, enforced = true))
        assertEquals("the account key still opens it", true, ownCopyOpens(backedUp = true, ownDoor = false, enforced = false))
        assertEquals(false, ownCopyOpens(backedUp = false, ownDoor = true, enforced = true))
    }
}
