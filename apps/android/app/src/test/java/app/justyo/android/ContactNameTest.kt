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
        val contact = uniffi.yo.YoContact(user = "u", handles = emptyList(), name = null, verified = false, unconfirmed = false,
            blocked = false, gone = false, outdated = false, accepted = false, bot = false)
        assertEquals(false, listed(contact, emptyList(), emptySet()))
        assertEquals("their Yo came", true, listed(contact, emptyList(), setOf("u")))
        assertEquals("asks already", true, listed(contact, listOf(Friend(name = "Mia", color = 0, user = "u")), emptySet()))
        assertEquals(true, listed(contact.copy(accepted = true), emptyList(), emptySet()))
        assertEquals("stays to unblock", true, listed(contact.copy(blocked = true), emptyList(), emptySet()))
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
