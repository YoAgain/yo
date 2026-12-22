package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.*
import java.util.concurrent.ConcurrentHashMap

/** What nobody got stays its account's: signed out in the middle of a batch (`Repository.absorb`), another one signed in. */
class UndeliveredYosTest {
    private class Vault : Secrets {
        val all = ConcurrentHashMap<String, ByteArray>()
        override fun read(name: String) = all[name]
        override fun write(name: String, value: ByteArray) { all[name] = value }
        override fun delete(name: String) { all.remove(name) }
        override fun names() = all.keys.toList()
    }
    private class Core : YoClient(NoHandle) { override fun close() = Unit }

    private var midway = { }
    /** The core's: notes whom each batch was of, and writes; [midway] runs before it does. */
    private inner class Kept(saved: ByteArray?, private val file: UndeliveredFile) : YoUndelivered(NoHandle) {
        private var users = saved?.decodeToString().orEmpty()
        override fun due() = users.isNotEmpty()
        override fun users() = users.split(",").filter { it.isNotEmpty() }
        override fun took(events: List<YoEvent>, client: YoClient, nowMs: ULong): Boolean {
            midway()
            users += events.filterIsInstance<YoEvent.NotSent>().joinToString("") { "${it.user}," }
            return file.write(users.toByteArray())
        }
        override fun close() = Unit
    }

    private val sessions = Sessions<YoClient>()
    private val vault = Vault()
    private val undelivered = UndeliveredYos(sessions, vault) { saved, file -> Kept(saved, file) }
    private val a = Core()
    private val b = Core()
    private fun ended(user: String) = listOf(YoEvent.NotSent(user, null, 1uL, MessageKind.Yo))
    private fun saved() = vault.all["undelivered"]?.decodeToString()
    private fun signOut() { sessions.end(); sessions.clearing { vault.all.clear() } }

    @Test fun signedOutAsTheBatchIsNotedNothingReachesTheNext() {
        sessions.begin(a)
        assertTrue(undelivered.took(ended("of A"), a))
        for (next in listOf(false, true)) {
            if (sessions.now?.client !== a) { signOut(); sessions.begin(a) }
            midway = { midway = { }; signOut(); if (next) { sessions.begin(b); undelivered.took(ended("of B"), b) } }
            assertFalse("its event is to come again", undelivered.took(ended("later of A"), a))
            assertEquals(if (next) "of B," else null, saved())
        }
        assertEquals(listOf("of B"), undelivered.of(b)?.users())
    }

    @Test fun signedOutBeforeItIsNotedThereIsNone() {
        sessions.begin(a)
        signOut()
        assertNull(undelivered.of(a))
        assertFalse(undelivered.took(ended("of A"), a))
        sessions.begin(b)
        assertFalse(undelivered.took(ended("of A"), a))
        assertEquals(emptyList<String>(), undelivered.of(b)?.users())
        assertNull(saved())
    }

    @Test fun itsClientOpenedAgainReadsWhatIsKept() {
        sessions.begin(a)
        undelivered.took(ended("friend"), a)
        sessions.reopened(b)
        assertEquals(listOf("friend"), undelivered.of(b)?.users())
    }
}
