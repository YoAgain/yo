package app.justyo.android

import android.content.Context

/** Said once on the start screen, to the person: another device has the account, and how many Yos from here were never sent.
 *  Kept until it was seen: Yo may hear of it with no window, and end before it has one. */
internal class ReplacedNote(private val vault: Secrets) {
    /** Before what waits is gone. Again for the same one, as Yo ended in between: some of it is gone already. */
    fun keep(inactive: Boolean, unsent: Int) {
        val most = maxOf(unsent, vault.read(KEY)?.let { String(it).toIntOrNull() } ?: 0)
        vault.write(KEY, most.toString().toByteArray())
        if (inactive) vault.write(OwnDeviceCleanup.REMOVED_INACTIVE_KEY, byteArrayOf(1)) else vault.delete(OwnDeviceCleanup.REMOVED_INACTIVE_KEY)
    }
    fun over() { vault.delete(KEY); vault.delete(OwnDeviceCleanup.REMOVED_INACTIVE_KEY) }

    /** Null: nothing to say. */
    fun text(words: (Int, Int?) -> String): String? {
        val inactive = vault.read(OwnDeviceCleanup.REMOVED_INACTIVE_KEY) != null
        val unsent = vault.read(KEY)?.let { String(it).toIntOrNull() ?: 0 } ?: if (inactive) 0 else return null
        val why = words(if (inactive) R.string.device_removed_inactive else R.string.device_replaced, null)
        return if (unsent > 0) "$why ${words(R.string.replaced_unsent, unsent)}" else why
    }
    fun text(context: Context) = text { id, number -> if (number == null) context.getString(id) else context.getString(id, number) }

    companion object { const val KEY = "replaced-unsent" }
}
