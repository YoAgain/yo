package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test

class ReplacedNoteTest {
    private val kept = HashMap<String, ByteArray>()
    private val vault = object : Secrets {
        override fun read(name: String) = kept[name]
        override fun write(name: String, value: ByteArray) { kept[name] = value }
        override fun delete(name: String) { kept.remove(name) }
        override fun names() = kept.keys.toList()
    }
    private fun said() = ReplacedNote(vault).text { id, number -> when (id) {
        R.string.device_replaced -> "Replaced."
        R.string.device_removed_inactive -> "Unused."
        else -> "Not sent: $number."
    } }

    @Test fun aReplacedPhoneSaysOnceHowManyYosWereNotSent() {
        assertEquals("nothing happened", null, said())
        ReplacedNote(vault).keep(inactive = false, unsent = 2)
        assertEquals("Replaced. Not sent: 2.", said())
        assertEquals("until it was seen, also after Yo ended", "Replaced. Not sent: 2.", said())
        ReplacedNote(vault).over()
        assertEquals("once", null, said())
    }
    @Test fun withNothingUnsentItSaysOnlyWhy() {
        ReplacedNote(vault).keep(inactive = false, unsent = 0)
        assertEquals("Replaced.", said())
        ReplacedNote(vault).keep(inactive = true, unsent = 1)
        assertEquals("Unused. Not sent: 1.", said())
    }
    @Test fun endedAsItWasSignedOutTheCountStays() {
        ReplacedNote(vault).keep(inactive = false, unsent = 3)
        ReplacedNote(vault).keep(inactive = false, unsent = 0)
        assertEquals("Replaced. Not sent: 3.", said())
    }
    /** The sign-out clears the vault right after. */
    @Test fun theVaultKeepsIt() = assertEquals(true, Vault.keeps(ReplacedNote.KEY))
}
