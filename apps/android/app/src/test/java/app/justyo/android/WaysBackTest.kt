package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test
import uniffi.yo.YoBackupStatus
import uniffi.yo.YoVaultDoor

/** The ways back on the Devices page: the cloud copy of the account and this phone's own are not the same. */
class WaysBackTest {
    private fun ways(door: Boolean, backedUp: Boolean, google: Boolean = true, used: Boolean = false) = WaysBack(
        if (door) listOf(YoVaultDoor(3u, byteArrayOf(1), 0u, used, null, null)) else emptyList(),
        YoBackupStatus.SAFE, passkeys = true, backedUp = backedUp, google = google).let { it.googleBackup to it.cloudBackup }

    @Test fun anIPhonesKeychainIsNotThisPhonesGoogleBackup() {
        assertEquals(R.string.ways_off to R.string.ways_on, ways(door = true, backedUp = false))
        assertEquals(R.string.ways_off to R.string.ways_used, ways(door = true, backedUp = false, used = true))
    }

    @Test fun thisPhonesOwnShowsOnce() {
        assertEquals(R.string.ways_on to null, ways(door = true, backedUp = true))
        assertEquals(R.string.ways_on to null, ways(door = false, backedUp = true))
        assertEquals(R.string.ways_off to null, ways(door = false, backedUp = false))
    }

    @Test fun fDroidHasNoGoogleBackup() {
        assertEquals(null to R.string.ways_on, ways(door = true, backedUp = false, google = false))
        assertEquals(null to null, ways(door = false, backedUp = false, google = false))
    }
}
