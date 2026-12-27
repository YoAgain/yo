package app.justyo.android

import java.io.File

/** "Send Crashes" switched off, as a small file of its own: there is off, whatever the preferences say. These are written
 *  later and may be lost on a full phone, which is on again. Only the person's own tap removes it. As iOS's `ReportsOff`. */
internal class ReportsOff(private val file: File, private val reserve: Reserve? = null) {
    /** Off in this process, whether it could be written or not. */
    @Volatile private var thisRun = false
    val there get() = thisRun || file.exists()
    /** What the preferences say, or their default. */
    fun on(stored: Boolean) = stored && !there

    /** At the start, with what the preferences hold (null: nothing): an "off" without its file, of a build before or as
     *  there was no room, gets it. */
    fun takeOver(stored: Boolean?) {
        if (stored == false) try { keep() } catch (_: java.io.IOException) {} // off for this run
    }
    /** Throws if it could not be written: off for this run all the same. */
    fun keep() {
        thisRun = true
        if (!file.exists()) reserve.write { file.outputStream().use { it.fd.sync() } }
    }
    fun remove() {
        check(!file.exists() || file.delete()) { "reports-off stays" }
        thisRun = false
    }
}
