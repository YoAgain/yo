package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.LeftOut
import uniffi.yo.NotAdded

/** A group's sheet: who is in it, who can be added, and why someone was not (as iOS's group-size.sh). */
class GroupRowsTest {
    private fun friend(name: String, user: String?, group: String? = null, blocked: Boolean = false, gone: Boolean = false) =
        Friend(name = name, color = 0, user = user, group = group, blocked = blocked, gone = gone)

    private val friends = listOf(friend("ZOE", "z"), friend("adam", "a"), friend("MIA", "m"), friend("BAD", "b", blocked = true),
        friend("OLD", "o", gone = true), friend("TYPED", null), friend("CREW", null, group = "g"))

    @Test fun membersAndFriendsToAddByName() {
        val rows = groupRows(friends, listOf("me", "z", "x", "b"), "me", "", "Yo User")
        assertEquals(listOf("BAD", "Yo User", "ZOE"), rows.members.map { it.name })
        assertEquals("never blocked, gone, a group or a name only typed", listOf("adam", "MIA"), rows.others.map { it.name })
    }

    @Test fun theSearchFindsInBoth() {
        val rows = groupRows(friends, listOf("me", "z"), "me", " a", "Yo User")
        assertEquals(emptyList<Person>(), rows.members)
        assertEquals(listOf("adam", "MIA"), rows.others.map { it.name })
        assertEquals("a new group: in the list's order", listOf("ZOE", "adam", "MIA"), groupChoices(friends, "").map { it.name })
    }

    /** Each name is looked up once, however many friends there are. */
    @Test fun aThousandFriendsAndFiftyMembers() {
        val many = (0 until 1000).map { friend("FRIEND$it", "u$it") }
        val members = (0 until 50).map { "u${it * 7}" }
        val rows = groupRows(many, members, null, "", "Yo User")
        assertEquals(50 to 950, rows.members.size to rows.others.size)
        assertEquals("every row has a key of its own", 1000, (rows.members + rows.others).map { it.user }.toSet().size)
    }

    @Test fun theLimitIsSaidOnceNear() {
        assertFalse(nearGroupSize(14, 20))
        assertTrue(nearGroupSize(15, 20))
        assertTrue("larger already", nearGroupSize(25, 20))
    }

    @Test fun whoCouldNotBeAddedByReason() {
        val left = listOf(LeftOut("a", NotAdded.FULL), LeftOut("b", NotAdded.BLOCKED), LeftOut("c", NotAdded.FULL),
            LeftOut("d", NotAdded.FULL), LeftOut("e", NotAdded.FULL))
        assertEquals(listOf(NotAdded.FULL to "A, C, D +1", NotAdded.BLOCKED to "B"), leftOutNames(left) { it.uppercase() })
        assertEquals(emptyList<Pair<NotAdded, String>>(), leftOutNames(emptyList()) { it })
    }
}
