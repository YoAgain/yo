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

    @Test fun aNamedContactKeepsItsName() {
        assertEquals("mia", name("mia", "other", "Mia B"))
    }
}
