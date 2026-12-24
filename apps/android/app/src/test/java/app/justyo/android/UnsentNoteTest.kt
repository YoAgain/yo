package app.justyo.android

import app.justyo.android.UnsentNote.Waiting
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** One notification for all that is unsent, never twice for the same Yo, over Yo's end. */
class UnsentNoteTest {
    private var full = false
    private val files = HashMap<String, ByteArray>()
    private val vault = object : Secrets {
        override fun read(name: String) = files[name]
        override fun write(name: String, value: ByteArray) { if (full) throw java.io.IOException("ENOSPC"); files[name] = value }
        override fun delete(name: String) { files.remove(name) }
        override fun names() = files.keys.toList()
    }
    /** Another process each time. */
    private val note get() = UnsentNote(vault)
    private fun w(vararg ids: String, core: Boolean = false) = Waiting(ids.toSet(), core)

    @Test fun oneForAllAndNeverAgainForThem() {
        assertEquals(false, note.tell(w()))
        assertEquals(true, note.tell(w("a", "b")))
        assertEquals(false, note.tell(w("a", "b")))
        assertEquals("one went", false, note.tell(w("b")))
        assertEquals("a new one", true, note.tell(w("b", "c")))
        note.look(w())
        assertEquals("nothing left behind", emptyMap<String, ByteArray>(), files)
    }

    /** Told of here, then sealed and in the outbox: the same Yo. */
    @Test fun goneOnToTheCoreItIsTheSame() {
        assertEquals(true, note.tell(w("a")))
        assertEquals(false, note.tell(w(core = true)))
        assertEquals("still there", false, note.tell(w(core = true)))
        note.look(w())
        assertEquals("all went: this is another", true, note.tell(w(core = true)))
        assertEquals(false, note.tell(w(core = true)))
        assertEquals("one kept here is another", true, note.tell(w("b", core = true)))
    }

    /** On its way right now, nobody knows: neither told of, nor gone and forgotten, or it would be told of twice. */
    @Test fun onItsWayNothingIsDecided() {
        val going = Waiting(emptySet(), core = false, unsure = true)
        assertEquals("not nothing", false, going.none)
        assertEquals(false, note.tell(going))
        assertEquals(true, note.tell(w(core = true)))
        note.look(going)
        assertEquals("the hub did not take it: the same", false, note.tell(w(core = true)))
        note.look(w())
        assertEquals("it took it: this is another", true, note.tell(w(core = true)))
    }

    /** Not on disk it might be told of again. */
    @Test fun notNotedItIsNotTold() {
        full = true
        assertThrows(java.io.IOException::class.java) { note.tell(w("a")) }
        full = false
        assertEquals(true, note.tell(w("a")))
    }
}
