package app.justyo.android

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.YoDevice
import uniffi.yo.YoException

class DeviceLimitTest {
    @Test fun aPlaceJustFreedIsSaidToTakeAWhileNotToRemoveAnother() {
        assertEquals(R.string.md_limit_wait, deviceLimitText(3))
        assertEquals(R.string.md_limit_wait, deviceLimitText(15))
        assertEquals(R.string.md_limit_remove_other, deviceLimitText(16))
    }

    /** Also where one can be chosen to go: 13 listed and full is a place just freed, never "the most devices". */
    @Test fun theChoosingPageSaysItToo() {
        assertEquals(R.string.md_limit_wait_or_choose, replaceDeviceText(13))
        assertEquals(R.string.md_limit_wait_or_choose, replaceDeviceText(15))
        assertEquals(R.string.md_limit_message, replaceDeviceText(16))
    }

    /** Before a device is let in: only a full account asks for one to go, never this one, the longest unused first. */
    @Test fun aFullAccountHasOneChosenBeforeLinking() {
        val devices = (1..16).map { YoDevice(it.toUByte(), 0uL, (100 - it).toULong(), "android/1", null) }
        assertNull("room for one more", devicesToChoose(devices.take(15), 3u))
        assertEquals((16 downTo 1).filter { it != 3 }, devicesToChoose(devices, 3u)!!.map { it.number.toInt() })
    }

    /** At the most devices of an account with a vault: one is asked for only once the passkey or recovery key opened it. */
    @Test fun aSignInThroughTheDoorGoesOnInPlaceOfTheChosenOne() = runBlocking {
        val full = YoException.DeviceLimit(listOf(YoDevice(4u, 0uL, 0uL, "cli/1", null)))
        val tried = mutableListOf<UByte?>()
        var asked = 0
        suspend fun signIn(chooses: Boolean, opens: Boolean = true, fullFor: Int = 1) = throughDoor(chooses,
            chosen = { asked++; it.devices.first().number }) { number ->
            tried += number
            if (!opens) throw YoException.NotOnYo()
            if (tried.size <= fullFor) throw full
            "in"
        }
        assertEquals("in", signIn(chooses = true))
        assertEquals(listOf(null, 4.toUByte()), tried)
        assertEquals(1, asked)
        tried.clear(); asked = 0
        assertEquals("the vault was written meanwhile: asked anew", "in", signIn(chooses = true, fullFor = 2))
        assertEquals(2, asked)
        tried.clear(); asked = 0
        assertTrue(runCatching { signIn(chooses = true, opens = false) }.exceptionOrNull() is YoException.NotOnYo)
        tried.clear()
        assertTrue(runCatching { signIn(chooses = false) }.exceptionOrNull() === full)
        assertEquals("nobody asked", 0, asked)
    }

    private class Link {
        var picked: UByte? = 2u
        val steps = mutableListOf<String>()
        fun tried(check: YoException? = null, remove: YoException? = null, approve: YoException? = null): Boolean {
            steps.clear()
            fun step(name: String, error: YoException?) { steps += name; error?.let { throw it } }
            return runBlocking {
                linkedMakingRoom(picked, { step("check", check) }, { step("remove $it", remove) }, { picked = null },
                    { step("approve", approve) })
            }
        }
    }

    @Test fun nothingIsRemovedForACodeThatIsOver() {
        for (error in listOf(YoException.Refused(404u), YoException.Refused(409u))) {
            val link = Link()
            assertFalse(link.tried(check = error))
            assertEquals(listOf("check"), link.steps)
            assertEquals(2.toUByte(), link.picked)
        }
        for (error in listOf(YoException.Network("offline"), YoException.Refused(429u), YoException.Refused(503u))) {
            val link = Link()
            assertThrows(YoException::class.java) { link.tried(check = error) }
            assertEquals("not known", listOf("check"), link.steps)
        }
    }

    @Test fun aRefusedRemovalSaysNothingAboutTheCode() {
        val link = Link()
        assertThrows(YoException.Refused::class.java) { link.tried(remove = YoException.Refused(404u)) }
        assertEquals(listOf("check", "remove 2"), link.steps)
        assertEquals(2.toUByte(), link.picked)
    }

    /** The code dies between the check and the approval, or the connection does. */
    @Test fun aSecondTryRemovesNoSecondDevice() {
        val expired = Link()
        assertFalse(expired.tried(approve = YoException.Refused(404u)))
        val offline = Link()
        assertThrows(YoException.Network::class.java) { offline.tried(approve = YoException.Network("offline")) }
        for (link in listOf(expired, offline)) {
            assertEquals(listOf("check", "remove 2", "approve"), link.steps)
            assertTrue(link.tried())
            assertEquals(listOf("approve"), link.steps)
        }
    }

    /** "New Device Linked" waits for the device: asked for at once, and for as long as its code is good. */
    @Test fun anApprovedDeviceIsAskedForAsLongAsItsCodeIsGood() {
        assertTrue(joinPauses().first() <= 3_000L)
        assertTrue(joinPauses().sum() >= 600_000L)
    }
}
