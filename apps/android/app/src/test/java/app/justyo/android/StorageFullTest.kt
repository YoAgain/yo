package app.justyo.android

import java.io.IOException
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class StorageFullTest {
    @Test fun aWriteWithoutRoomIsAFullPhone() {
        assertTrue(StorageFullGate.isFull(IOException("write failed: ENOSPC (No space left on device)")))
        assertTrue(StorageFullGate.isFull(IOException("No space left on device")))
        // The system's error beneath the one thrown.
        assertTrue(StorageFullGate.isFull(IllegalStateException("save", IOException("write failed: ENOSPC"))))
    }

    /** The core's database out of room: a plain Yo not sent or received says so too. */
    @Test fun theCoresDatabaseWithoutRoomIsAFullPhone() {
        assertTrue(StorageFullGate.isFull(uniffi.yo.YoException.Save("Full")))
        assertFalse(StorageFullGate.isFull(uniffi.yo.YoException.Save("Busy")))
    }

    @Test fun anyOtherFailureIsNot() {
        assertFalse(StorageFullGate.isFull(IOException("write failed: EACCES (Permission denied)")))
        assertFalse(StorageFullGate.isFull(IOException()))
        assertFalse(StorageFullGate.isFull(IllegalStateException("no room in the queue")))
    }

    @Test fun toldOnceUntilAWriteWentThrough() {
        val gate = StorageFullGate()
        assertFalse("nothing told, nothing to take away", gate.written())
        assertTrue("the first failure tells", gate.failed())
        assertFalse("told once", gate.failed())
        assertTrue("a write went: the hint goes", gate.written())
        assertFalse("gone once", gate.written())
        assertTrue("full again: told again", gate.failed())
    }
}
