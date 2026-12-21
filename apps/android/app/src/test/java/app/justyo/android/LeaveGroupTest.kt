package app.justyo.android

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.yo.GroupLeaving
import uniffi.yo.YoException

/** Leaving a group (as iOS's leave-group.sh): the last member's goes at once, its media queue empties. */
class LeaveGroupTest {
    private fun steps(how: GroupLeaving): List<String> {
        val steps = mutableListOf<String>()
        runBlocking { leaveInOrder({ how }, { steps += "picture" }, { steps += "leave" }) }
        return steps
    }

    @Test fun theLastMemberLeavesAtOnceOthersAreToldFirst() {
        assertEquals("nobody else: no picture, no wait", listOf("leave"), steps(GroupLeaving.ALONE))
        assertEquals(listOf("picture", "leave"), steps(GroupLeaving.OTHERS))
        assertEquals("left already", emptyList<String>(), steps(GroupLeaving.GONE))
    }

    @Test fun notKnownWhoIsInItIsNotEmpty() {
        assertThrows(YoException.Network::class.java) {
            runBlocking { leaveInOrder({ throw YoException.Network("offline") }, { error("told") }, { error("left") }) }
        }
    }

    private val family = Friend(name = "FAMILY", color = 0, group = "ab")

    @Test fun aGroupLeftIsNotAskedAboutAnyMore() {
        val asked = AppState().foundEmpty(family, emptySet())
        assertEquals("a Yo found nobody in it", family, asked.emptyGroup)
        assertNull("left, here or on another device", asked.withoutLeft(setOf("group:ab")).emptyGroup)
        assertEquals("another one left", family, asked.withoutLeft(setOf("group:cd")).emptyGroup)
        assertNull(AppState().withoutLeft(setOf("group:ab")).emptyGroup)
    }

    @Test fun theLeftPictureOfAGroupBeingLeftAsksNothing() {
        assertNull(AppState().foundEmpty(family, setOf("group:ab")).emptyGroup)
        assertEquals("another one is left", family, AppState().foundEmpty(family, setOf("group:cd")).emptyGroup)
    }

    @Test fun whatWaitsForAGroupThatIsOverIsDropped() {
        fun over(error: Exception, target: String = "group:ab", left: Boolean = false) =
            groupMediaOver(error, target, { it is YoException.Network }) { left }
        assertTrue("nobody left in it", over(YoException.GroupEmpty()))
        assertTrue("out of it", over(YoException.Protocol("protocol: not in this group"), left = true))
        assertFalse("still in it: kept for a tap", over(YoException.Protocol("protocol: other")))
        assertFalse("later: tried again", over(YoException.Network("offline"), left = true))
        assertFalse("a friend's: kept for a tap", over(YoException.NotOnYo(), target = "0123", left = true))
        assertFalse(over(IllegalStateException(), left = true))
    }
}
