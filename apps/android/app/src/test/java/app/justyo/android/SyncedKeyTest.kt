package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.oy.SyncedItem

/** What goes into the Google item: the account key as ever, but never once this device knows of the account's vault. */
class SyncedKeyTest {
    private fun item(key: Byte) =
        SyncedItem("MIA", byteArrayOf(1), byteArrayOf(key), false, false, false, false, null, null, 3, null)
    private val raw = item(7)
    private val door = item(9)
    private val stored = item(5)

    private fun write(new: SyncedItem? = null, stored: SyncedItem? = null, isDoor: Boolean = false, inVault: Boolean = false,
                      wanted: Boolean = true) = SyncedAccountRules.toWrite(raw, new, stored, isDoor, inVault, wanted)

    @Test fun withoutAVaultTheKeyGoesInWhateverTheHubSays() {
        assertSame(raw, write())
        assertSame("an update from 1.0.3", raw, write(stored = stored))
    }

    @Test fun linkedIntoAVaultNothingButADoorDoes() {
        assertNull("no backup, and said so", write(inVault = true))
        assertNull("what is there stays", write(stored = stored, inVault = true))
        assertSame(door, write(new = door, stored = stored, inVault = true))
    }

    @Test fun aDoorIsNeverReplacedByTheKey() {
        for (inVault in listOf(false, true)) assertNull(write(stored = stored, isDoor = true, inVault = inVault))
        assertSame(door, write(new = door, stored = stored, isDoor = true, inVault = true))
    }

    @Test fun turnedOffWhatStaysLeavesTheCloud() {
        assertSame(stored, write(stored = stored, inVault = true, wanted = false))
        assertNull(write(inVault = true, wanted = false))
    }
}
