package app.justyo.android

import java.io.File
import java.io.IOException
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** "Send Crashes" switched off is the person's: only their own tap has it on again. */
class ReportsOffTest {
    @get:Rule val folder = TemporaryFolder()
    private val file get() = File(folder.root, "reports-off")
    private fun started() = ReportsOff(file)

    @Test fun offOutlastsPreferencesThatAreLost() {
        val off = started()
        off.takeOver(null)
        assertTrue("never chosen", off.on(true) && !file.exists())
        off.keep()
        assertFalse(off.on(true))
        assertFalse("after a restart with nothing saved, the default", started().on(true))
        off.remove()
        assertTrue("their own tap", off.on(true) && started().on(true))
    }

    @Test fun oneSwitchedOffInABuildBeforeIsTakenOver() {
        started().takeOver(false)
        assertFalse(started().on(true))
        started().run { remove(); takeOver(true) }
        assertTrue(started().on(true))
    }

    /** No room for it: off for this run, and the page hears why. */
    @Test fun notWrittenItIsOffForThisRun() {
        val nowhere = ReportsOff(File(folder.newFile("a file"), "reports-off"))
        assertThrows(IOException::class.java) { nowhere.keep() }
        assertFalse(nowhere.on(true))
    }
}
