package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class OwnDeviceCleanupTest {
    private class MemoryStore {
        var bytes: ByteArray? = null
        fun make() = OwnDeviceCleanup(read = { bytes }, write = { bytes = it })
    }

    @Test
    fun signInLoopRemovesNeverFetchedPreviousDevice() {
        val store = MemoryStore()
        val cleanup = store.make()
        assertEquals(emptyList<String>(), cleanup.onRegistered("u1", "id1"))
        assertEquals(listOf("id1"), cleanup.onRegistered("u1", "id2"))

        val removed = mutableListOf<String>()
        val errors = cleanup.cleanup("u1", "id2") { n ->
            removed.add(n)
            OwnDeviceRemovalResult.Done
        }
        assertTrue(errors.isEmpty())
        assertEquals(listOf("id1"), removed)
        assertFalse(cleanup.hasPending("u1"))
    }

    @Test
    fun fetchedDeviceIsNeverRemoved() {
        val store = MemoryStore()
        val cleanup = store.make()
        cleanup.onRegistered("u1", "id1")
        cleanup.markFetched("u1", "id1")
        assertEquals(emptyList<String>(), cleanup.onRegistered("u1", "id2"))
        assertFalse(cleanup.hasPending("u1"))
    }

    @Test
    fun otherInstallDeviceIsNeverRemoved() {
        val installA = MemoryStore()
        val installB = MemoryStore()
        installA.make().onRegistered("u1", "id1")
        assertEquals(emptyList<String>(), installB.make().onRegistered("u1", "id2"))
    }

    @Test
    fun transientFailureRetriesAtNextStart() {
        val store = MemoryStore()
        val cleanup = store.make()
        cleanup.onRegistered("u1", "id1")
        cleanup.onRegistered("u1", "id2")

        val errors = cleanup.cleanup("u1", "id2") { OwnDeviceRemovalResult.Retry("offline") }
        assertEquals(1, errors.size)
        assertTrue(cleanup.hasPending("u1"))

        val nextStart = store.make()
        assertTrue(nextStart.hasPending("u1"))
        val retried = mutableListOf<String>()
        val errors2 = nextStart.cleanup("u1", "id2") { n ->
            retried.add(n)
            OwnDeviceRemovalResult.Done
        }
        assertTrue(errors2.isEmpty())
        assertEquals(listOf("id1"), retried)
        assertFalse(nextStart.hasPending("u1"))
    }

    @Test
    fun replacedAndInactiveMessages() {
        assertEquals(
            "This device was removed because it wasn't used for a long time. Link it again from your other device.",
            OwnDeviceCleanup.replacedMessage(inactive = true),
        )
        assertEquals(
            "Your account is in use on another device.",
            OwnDeviceCleanup.replacedMessage(inactive = false),
        )
    }
}
