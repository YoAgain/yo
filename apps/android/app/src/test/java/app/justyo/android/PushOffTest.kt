package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.oy.Header
import uniffi.oy.HttpResult
import uniffi.oy.HttpTransport
import uniffi.yo.StateDb
import uniffi.yo.StateDiagnostics
import java.io.File
import java.nio.file.Files

/** A sign-out the hub did not confirm (`PushOff`): its state kept aside with its key until the copy is done with. */
class PushOffTest {
    private class Map : Secrets {
        val values = mutableMapOf<String, ByteArray>()
        override fun read(name: String) = values[name]
        override fun write(name: String, value: ByteArray) { values[name] = value }
        override fun delete(name: String) { values.remove(name) }
        override fun names() = values.keys.toList()
    }
    private val quiet = object : StateDiagnostics { override fun failure(kind: String) {} }
    private val key = ByteArray(32) { 7 }
    /** A hub the copies must never reach: they hold no account. */
    private val unasked = object : HttpTransport {
        override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult =
            throw AssertionError("asked the hub: $method $path")
        override fun opened(method: String, path: String, status: UShort) {}
    }

    private fun state(dir: File): File = File(dir, "yo-state-v3.sqlite").also { StateDb.openFresh(it.path, key, quiet) }

    @Test fun theStateIsKeptAsideWithItsKeyAndGoesWhenDone() {
        val dir = Files.createTempDirectory("pushoff").toFile()
        val secrets = Map()
        val off = PushOff(dir, secrets, quiet)
        assertFalse(off.pending)
        assertTrue(off.park(state(dir), key))
        assertTrue(off.pending)
        val kept = secrets.values.filterKeys { it.startsWith(PushOff.KEY) }
        assertEquals(1, kept.size)
        assertArrayEquals(key, kept.values.single())
        assertTrue("its own files, never the account's", File(dir, "yo-pushoff").listFiles().orEmpty().any { it.name.endsWith(".sqlite") })
        // No account in it: the copy never asks the hub, it is done with (nothing to retry for ever).
        off.retry(unasked)
        assertFalse(off.pending)
        assertTrue(secrets.values.keys.none { it.startsWith(PushOff.KEY) })
        dir.deleteRecursively()
    }

    @Test fun eachSignOutKeepsItsOwnEntry() {
        val dir = Files.createTempDirectory("pushoff").toFile()
        val secrets = Map()
        val off = PushOff(dir, secrets, quiet)
        assertTrue(off.park(state(dir), key))
        assertTrue(off.park(state(dir), key))
        assertEquals("a second sign-out never drops the first one's", 2, secrets.values.keys.count { it.startsWith(PushOff.KEY) })
        assertEquals("one snapshot file each", 2, File(dir, "yo-pushoff").listFiles().orEmpty().size)
        dir.deleteRecursively()
    }

    @Test fun aCopyWithoutItsKeyGoes() {
        val dir = Files.createTempDirectory("pushoff").toFile()
        val secrets = Map()
        val off = PushOff(dir, secrets, quiet)
        assertTrue(off.park(state(dir), key))
        secrets.values.keys.filter { it.startsWith(PushOff.KEY) }.forEach { secrets.delete(it) }
        off.retry(unasked)
        assertFalse(off.pending)
        dir.deleteRecursively()
    }

    @Test fun aKeyOfNoEntryIsTidiedAway() {
        val dir = Files.createTempDirectory("pushoff").toFile()
        val secrets = Map()
        val off = PushOff(dir, secrets, quiet)
        // A park cut off after its key, before its entry was in place.
        secrets.write(PushOff.KEY + "cut-off", key)
        File(dir, "yo-pushoff").mkdirs()
        File(dir, "yo-pushoff/cut-off.part").writeBytes(byteArrayOf(1))
        assertTrue("the leftovers are something to retry", off.pending)
        off.retry(unasked)
        assertFalse(off.pending)
        assertTrue(secrets.values.keys.none { it.startsWith(PushOff.KEY) })
        assertFalse(File(dir, "yo-pushoff/cut-off.part").exists())
        dir.deleteRecursively()
    }

    @Test fun theVaultKeepsTheKeysThroughTheSignOut() {
        assertTrue(Vault.keeps(PushOff.KEY + "0b8f"))
        assertTrue(Vault.keeps(PushOff.KEY + "0b8f.bak"))
        assertFalse(Vault.keeps("recovery"))
    }
}
