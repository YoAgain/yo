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
    }
    private val quiet = object : StateDiagnostics { override fun failure(kind: String) {} }
    private val key = ByteArray(32) { 7 }

    @Test fun theStateIsKeptAsideWithItsKeyAndGoesWhenDone() {
        val dir = Files.createTempDirectory("pushoff").toFile()
        val secrets = Map()
        val off = PushOff(dir, secrets, quiet)
        assertFalse(off.pending)
        // A database of the core's schema, holding no account: the files and the key go aside.
        val state = File(dir, "yo-state-v3.sqlite")
        StateDb.openFresh(state.path, key, quiet)
        assertTrue(off.park(state, key))
        assertTrue(off.pending)
        assertArrayEquals(key, secrets.read(PushOff.KEY))
        assertTrue("its own files, never the account's", File(dir, "yo-pushoff.sqlite").exists())
        // No account in it: the copy never asks the hub, it is done with (nothing to retry for ever).
        val hub = object : HttpTransport {
            override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult =
                throw AssertionError("asked the hub: $method $path")
            override fun opened(method: String, path: String, status: UShort) {}
        }
        off.retry(hub)
        assertFalse(off.pending)
        assertNull(secrets.read(PushOff.KEY))
        dir.deleteRecursively()
    }

    @Test fun aCopyWithoutItsKeyGoes() {
        val dir = Files.createTempDirectory("pushoff").toFile()
        val secrets = Map()
        val off = PushOff(dir, secrets, quiet)
        val state = File(dir, "yo-state-v3.sqlite")
        StateDb.openFresh(state.path, key, quiet)
        assertTrue(off.park(state, key))
        secrets.delete(PushOff.KEY)
        off.retry(object : HttpTransport {
            override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult =
                throw AssertionError("asked the hub")
            override fun opened(method: String, path: String, status: UShort) {}
        })
        assertFalse(off.pending)
        dir.deleteRecursively()
    }

    @Test fun theVaultKeepsTheKeyThroughTheSignOut() {
        assertTrue(Vault.keeps(PushOff.KEY))
    }
}
