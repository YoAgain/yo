package app.justyo.android

import app.justyo.android.SyncedAccountRules.KEY
import app.justyo.android.SyncedAccountRules.toCloud
import android.app.KeyguardManager
import android.content.Context
import com.google.android.gms.auth.blockstore.Blockstore
import com.google.android.gms.auth.blockstore.DeleteBytesRequest
import com.google.android.gms.auth.blockstore.RetrieveBytesRequest
import com.google.android.gms.auth.blockstore.StoreBytesData
import com.google.android.gms.tasks.Task
import com.google.android.gms.tasks.Tasks
import java.util.concurrent.TimeUnit
import uniffi.oy.SyncedItem
import uniffi.oy.syncedItemDecode
import uniffi.oy.syncedItemEncode
import uniffi.oy.syncedItemDoor
import uniffi.oy.syncedItemUpgraded

/**
 * The account item in Google Block Store, as iOS keeps it in the iCloud Keychain (format and parsing: the core's
 * `keychain` module): a new phone with the same Google account signs in by itself. Key material goes to Google's cloud
 * only end-to-end encrypted (Oy's protocol/SPEC.md on the platform keychain): without that
 * assurance the item stays on the phone for a device-to-device transfer only. Callers run on IO.
 *
 * Block Store's cloud copy travels in Google's device backup: `isEndToEndEncryptionAvailable()` is false both without
 * a screen lock and while "Backup by Google" is off (Block Store logs "no backup account found"), so the reason shown
 * comes from the keyguard, not from that answer alone.
 */
internal class SyncedAccount(context: Context) {
    private val client = Blockstore.getClient(context)
    private val keyguard = context.getSystemService(KeyguardManager::class.java)


    private fun <T> Task<T>.result(): T = Tasks.await(this, 10, TimeUnit.SECONDS)

    /** The stored item in today's format; none when there is none. Throws when Block Store did not answer. */
    fun read(): SyncedItem? {
        val response = client.retrieveBytes(RetrieveBytesRequest.Builder().setKeys(listOf(KEY)).build()).result()
        // An item of today, or the door item of an account with a vault (Oy spec 2.6).
        val item = response.blockstoreDataMap[KEY]?.bytes?.let(::syncedItemDecode) ?: return null
        return if (syncedItemDoor(item) != null) item else syncedItemUpgraded(item)
    }

    /**
     * Stores the item; true when its copy is in Google's cloud (`wanted`, and end-to-end encrypted, checked each time).
     * Throws when not stored.
     */
    fun write(item: SyncedItem, wanted: Boolean): Boolean {
        val cloud = toCloud(wanted, endToEnd())
        client.storeBytes(StoreBytesData.Builder().setKey(KEY).setBytes(syncedItemEncode(item))
            .setShouldBackupToCloud(cloud).build()).result()
        return cloud
    }

    private fun endToEnd() = runCatching { client.isEndToEndEncryptionAvailable().result() }.getOrDefault(false)

    /** What keeps the cloud copy away right now; none when it can be made. */
    fun missing(): CloudMissing? = when {
        !keyguard.isDeviceSecure -> CloudMissing.SCREEN_LOCK
        endToEnd() -> null
        else -> CloudMissing.DEVICE_BACKUP
    }

    /** Throws when Block Store did not take it. */
    fun delete() {
        client.deleteBytes(DeleteBytesRequest.Builder().setKeys(listOf(KEY)).build()).result()
    }
}
