package app.justyo.android

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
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

    private val full = IOException("write failed: ENOSPC (No space left on device)")

    /** The hint hides after 6 s; the next photo that cannot be kept says it again, never nothing. */
    @Test fun anActionOnAFullPhoneAlwaysSaysSo() {
        Problems.clear(); StorageFull.written()
        val hint = uniffi.yo.productProblemText(uniffi.yo.ProductProblem.STORAGE_FULL, Words)
        for (time in 1..3) {
            Problems.report(full)
            assertEquals("time $time", hint, Problems.text.value)
            Problems.resolve(uniffi.yo.ProductProblem.STORAGE_FULL)  // as after its 6 s
        }
        StorageFull.failed(full)
        assertNull("a write in the background: once", Problems.text.value)
        Problems.report(full)
        StorageFull.written()
        assertNull("room again: the hint goes", Problems.text.value)
    }

    /** The preview is only a preview: without room for it the photo itself is still kept, and the phone still told full. */
    @Test fun aReceivedPhotoIsKeptWithoutItsPreview() {
        val steps = mutableListOf<String>()
        var told: Exception? = null
        keepReceived({ steps += "media" }, { steps += "preview"; throw full }) { told = it }
        assertEquals(listOf("media", "preview"), steps)
        assertEquals("a full phone is told", full, told)
    }

    /** What follows (its acknowledgement at the hub) never comes for one not stored. */
    @Test fun aReceivedPhotoNotStoredIsNoneToAcknowledge() {
        val steps = mutableListOf<String>()
        assertThrows(IOException::class.java) { keepReceived({ throw full }, { steps += "preview" }) { steps += "told" } }
        assertEquals(emptyList<String>(), steps)
    }
}
