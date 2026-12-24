package app.justyo.android

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test
import uniffi.yo.YoBackupStatus
import uniffi.yo.YoVaultDoor

/** The ways back on Security: another device's cloud copy is not this phone's. */
class WaysBackTest {
    private fun cloud(used: Boolean?, own: Boolean = false) = WaysBack(
        listOfNotNull(used?.let { YoVaultDoor(3u, byteArrayOf(1), 0u, it, null, null) }),
        YoBackupStatus.SAFE, passkeys = true, ownDoor = byteArrayOf(1).takeIf { own }).cloudBackup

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
        val more = off.withDevice()
        assertNotEquals("a device more", off.waysKey, more.waysKey)
        assertNotEquals("one more, the bar of the one before still up", more.waysKey, more.withDevice().waysKey)
        assertEquals("the bar closed", more.waysKey, more.copy(deviceAdded = false).waysKey)
        assertNotEquals("its own cloud copy", off.copy(backedUp = true).waysKey, off.copy(backedUp = false).waysKey)
        assertEquals("nothing of theirs", off.waysKey, off.copy(busy = true, sent = 5).waysKey)
    }

    /** The hub's vault first: a key confirmed elsewhere is no reason to warn, not even for a moment. Not reached: the
     *  copy here speaks, the page does not stay empty. */
    @Test fun theVaultIsReadBeforeTheWaysBack() = runBlocking {
        val warns = WaysBack(emptyList(), YoBackupStatus.ONLY_THIS_DEVICE, true, devices = 2)
        val fine = WaysBack(emptyList(), YoBackupStatus.SAFE, true)
        val door = listOf(YoVaultDoor(1u, byteArrayOf(2), 0u, true, null, null))
        var synced = false; var shown: List<YoVaultDoor>? = null
        val ways: suspend () -> WaysBack? = { if (synced) fine else warns }
        assertEquals("warned of what is set right", fine, readVault({ synced = true; door }, { shown = it }, ways))
        assertEquals(door, shown)
        synced = false
        assertEquals("offline: as the copy here has it", warns, readVault({ throw java.io.IOException() }, { shown = it }, ways))
        assertEquals("not asked for", null, readVault({ door }, { shown = it }, null))
    }

    /** Each device has a door of its own: used once any of them was, whichever comes first. */
    @Test fun severalCloudCopiesAreOneLine() {
        fun line(vararg used: Boolean) = WaysBack(used.map { YoVaultDoor(3u, byteArrayOf(1), 0u, it, null, null) },
            YoBackupStatus.SAFE, passkeys = true).cloudBackup
        assertEquals(R.string.ways_used, line(false, true))
        assertEquals(R.string.ways_not_confirmed, line(false, false))
        assertEquals(null, line())
    }

    /** An iPhone's beside this phone's own: that one is told of, by itself. */
    @Test fun anothersCopyIsToldBesideThisPhonesOwn() {
        fun line(own: Boolean, other: Boolean) = WaysBack(listOf(YoVaultDoor(3u, byteArrayOf(1), 0u, own, null, null),
            YoVaultDoor(3u, byteArrayOf(2), 0u, other, null, null)), YoBackupStatus.SAFE, passkeys = true,
            ownDoor = byteArrayOf(1)).cloudBackup
        assertEquals(R.string.ways_used, line(own = false, other = true))
        assertEquals("used was this phone's own", R.string.ways_not_confirmed, line(own = true, other = false))
    }

    /** The vault's door was taken out: the copy here opens nothing once the account key no longer does. */
    @Test fun aCopyWithAnOldDoorIsNoWayBack() {
        assertEquals(false, ownCopyOpens(backedUp = true, ownDoor = false, enforced = true))
        assertEquals(true, ownCopyOpens(backedUp = true, ownDoor = true, enforced = true))
        assertEquals("the account key still opens it", true, ownCopyOpens(backedUp = true, ownDoor = false, enforced = false))
        assertEquals(false, ownCopyOpens(backedUp = false, ownDoor = true, enforced = true))
    }
}
