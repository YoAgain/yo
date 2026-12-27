package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test

class ContactNameTest {
    private fun name(old: String?, handle: String? = null, profile: String? = null) = contactName(old, handle, profile, "Yo User")

    @Test fun aNewContactTakesItsUsernameThenItsProfileName() {
        assertEquals("mia", name(null, "mia", "Mia B"))
        assertEquals("Mia B", name(null, null, "Mia B"))
        assertEquals("Yo User", name(null))
    }

    @Test fun aPlaceholderGivesWayToANameLearnedLater() {
        assertEquals("mia", name("Yo User", "mia"))
        assertEquals("Mia B", name("Yo User", null, "Mia B"))
        assertEquals("Yo User", name("Yo User"))
    }

    /** A sender's profile is theirs to fill: a blank name is none. */
    @Test fun aBlankNameIsNone() {
        assertEquals("Yo User", name(null, null, " "))
        assertEquals("Mia B", name("", "", "Mia B"))
    }

    /** Whoever the core made a contact by itself (a yes, a connect link, a first Yo) is kept without a name: it gets the
     *  bar's. A name kept already stays, a request and the placeholder are never kept. */
    @Test fun aContactKeptWithoutANameGetsTheBars() {
        fun kept(name: String?, color: Int?) = uniffi.yo.YoFriend("u", name, color?.toUByte(), false, false)
        val row = Friend(name = "HOME_LIGHTS", color = 3, user = "u")
        fun due(kept: uniffi.yo.YoFriend, row: Friend) = nameDue(kept, row, "Yo User")
        assertEquals(true, due(kept(null, null), row))
        assertEquals(true, due(kept(null, 3), row))
        assertEquals(false, due(kept("Lights", 1), row))
        assertEquals(false, due(kept(null, null), row.copy(name = "Yo User")))
        assertEquals(false, due(kept(null, null), row.copy(request = true)))
        // Too long for the storage: its color goes up once, then nothing is due.
        assertEquals(false, due(kept(null, 3), row.copy(name = "x".repeat(65))))
    }

    /** A linked device's core knows removed friends as contacts nobody said yes to: no request without a Yo. */
    @Test fun aRemovedFriendIsNoRequestOnALinkedDevice() {
        val contact = uniffi.yo.YoContact(user = "u", handles = emptyList(), name = null, verified = false, code = false, unconfirmed = false,
            blocked = false, gone = false, outdated = false, accepted = false, bot = false)
        assertEquals(false, listed(contact, emptyList(), emptySet()))
        assertEquals("their Yo came", true, listed(contact, emptyList(), setOf("u")))
        assertEquals("asks already", true, listed(contact, listOf(Friend(name = "Mia", color = 0, user = "u")), emptySet()))
        assertEquals(true, listed(contact.copy(accepted = true), emptyList(), emptySet()))
        assertEquals("stays to unblock", true, listed(contact.copy(blocked = true), emptyList(), emptySet()))
    }

    /** A member of a group who is no friend wrote to it: the Yo is on the group's bar, no request beside it (seen with 24
     *  members, issue #56). Their own Yo still is one. */
    @Test fun aStrangersYoToAGroupIsNoRequest() {
        fun contact(user: String, accepted: Boolean = false) = uniffi.yo.YoContact(user = user, handles = listOf(user), name = null, verified = false, code = false,
            unconfirmed = false, blocked = false, gone = false, outdated = false, accepted = accepted, bot = false)
        val yo = uniffi.yo.MessageKind.Yo
        val toGroup = uniffi.yo.YoEvent.GroupMessage("g", "mia", 1uL, yo)
        val read = listOf(contact("mia"), contact("leo", accepted = true))
        assertEquals(listOf("leo"), broughtBy(listOf(toGroup, uniffi.yo.YoEvent.Message("leo", 2uL, yo)), read, setOf("leo")).map { it.user })
        assertEquals("asks already", listOf("mia"), broughtBy(listOf(toGroup), listOf(contact("mia")), setOf("mia")).map { it.user })
        assertEquals("their own", listOf("mia"), broughtBy(listOf(toGroup, uniffi.yo.YoEvent.Message("mia", 3uL, yo)), listOf(contact("mia")), emptySet()).map { it.user })
        assertEquals(setOf("mia"), asking(listOf(toGroup, uniffi.yo.YoEvent.NewChat("mia"))))
        assertEquals(emptySet<String>(), asking(listOf(toGroup)))
    }

    /** With no row of their own the list does not know them: the group's bar said "Yo from ?". */
    @Test fun aStrangerIsNamedOnTheGroupsBar() {
        assertEquals(uniffi.yo.ListChange.SenderNamed("mia", "MIA"), strangerNamed("mia", "MIA", listed = false))
        assertEquals("their row names them", null, strangerNamed("mia", "MIA", listed = true))
        assertEquals("not known: it heals later", null, strangerNamed("mia", null, listed = false))
        assertEquals(null, strangerNamed("mia", " ", listed = false))
    }

    /** Removed on another device: off the list here too, though the core still has the contact. */
    @Test fun aFriendRemovedOnAnotherDeviceLeavesTheList() {
        fun gone(user: String?, blocked: Boolean = false, request: Boolean = false, storage: Set<String> = setOf("leo"), arrived: Set<String> = emptySet()) =
            removedElsewhere(user, blocked, request, storage, arrived)
        assertEquals(true, gone("mia"))
        assertEquals("still a friend", false, gone("leo"))
        assertEquals("only typed", false, gone(null))
        assertEquals("requests are not kept there", false, gone("mia", request = true))
        assertEquals("stays to unblock", false, gone("mia", blocked = true))
        assertEquals("made on another device just now, or their Yo came", false, gone("mia", arrived = setOf("mia")))
        assertEquals("the storage was not read yet", false, gone("mia", storage = emptySet()))
    }

    /** Contacts merged into the rows: by user, else by the name of one kept without a user; new ones at the end. */
    @Test fun contactsFindTheirRows() {
        fun contact(user: String, handle: String, accepted: Boolean = true) = uniffi.yo.YoContact(user = user, handles = listOf(handle),
            name = null, verified = false, code = false, unconfirmed = false, blocked = false, gone = false, outdated = false, accepted = accepted, bot = false)
        val before = listOf(Friend(name = "Home", color = 1, group = "g"), Friend(name = "Mia B", color = 2, user = "u1"), Friend(name = "LEO", color = 3))
        val rows = FriendRows(before).apply {
            merge(contact("u2", "leo"), "Yo User"); merge(contact("u1", "mia", accepted = false), "Yo User")
            for (n in 3..5) merge(contact("u$n", "new$n"), "Yo User")
            merge(contact("u4", "again"), "Yo User")
        }
        assertEquals(before.map { it.key }, rows.rows.take(3).map { it.key })
        assertEquals(listOf(null, "u1", "u2", "u3", "u4", "u5"), rows.rows.map { it.user })
        assertEquals(listOf("Home", "Mia B", "LEO", "new3", "new4", "new5"), rows.rows.map { it.name })
        assertEquals(true, rows.of("u1")!!.request)
        assertEquals("a color not used yet", 6, rows.rows.map { it.color }.toSet().size)
    }

    /** What the storage does not take is kept by the user id alone, as iOS does; their Yo goes all the same. */
    @Test fun onlyANameTheStorageTakesIsStored() {
        assertEquals("Mia B", storableName("Mia B"))
        assertEquals("é".repeat(32), storableName("é".repeat(32)))
        assertEquals(null, storableName("é".repeat(33)))
        assertEquals(null, storableName("Mia\nB"))
        assertEquals(null, storableName("  "))
    }

    @Test fun aNamedContactKeepsItsName() {
        assertEquals("mia", name("mia", "other", "Mia B"))
    }
}
