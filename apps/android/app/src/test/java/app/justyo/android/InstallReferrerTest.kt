package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

/** justyo.co/NAME's Play link (`&referrer=yo_invite%3DNAME`): the name on the first start, once. */
class InstallReferrerTest {
    @Test fun theInvitedNameOfTheReferrer() {
        assertEquals("Anna", referrerInvite("yo_invite=Anna"))
        assertEquals("Jo Jo", referrerInvite("yo_invite=Jo%20Jo"))
        assertEquals("😎Max", referrerInvite("utm_source=x&yo_invite=%F0%9F%98%8EMax"))
        assertEquals("Leo", referrerInvite("yo_invite=+Leo+"))
        // Not ours, empty, broken or not a name.
        for (other in listOf(null, "", "utm_source=google-play&utm_medium=organic", "yo_invite=", "yo_invite",
                "yo_invite=%E0%A4", "yo_invite=a%2Fb", "invite=Anna", "yo_invite=" + "x".repeat(65))) {
            assertNull(other, referrerInvite(other))
        }
    }

    private class Store { var read = false; var asked = 0; val invited = mutableListOf<String>() }

    private fun start(store: Store, answer: Pair<String?, Boolean>, valid: (String) -> Boolean = { true }) =
        InstallReferrerOnce({ store.read }, { store.read = true })
            .run({ done -> store.asked++; done(answer.first, answer.second) }, valid) { store.invited += it }

    @Test fun readOnceThenNeverAgain() {
        val store = Store()
        start(store, "yo_invite=Anna" to true)
        start(store, "yo_invite=Anna" to true)
        assertEquals(listOf("Anna"), store.invited)
        assertEquals("asked once", 1, store.asked)
    }

    @Test fun aPassingFailureIsAskedAgainAtTheNextStart() {
        val store = Store()
        start(store, null to false)
        assertFalse(store.read)
        start(store, "yo_invite=Anna" to true)
        assertEquals(listOf("Anna"), store.invited)
        assertEquals(2, store.asked)
    }

    @Test fun noReferrerOrAnInvalidNameIsFinalAndInvitesNobody() {
        val none = Store()
        start(none, null to true)
        assertTrue(none.read)
        val invalid = Store()
        start(invalid, "yo_invite=404" to true, valid = { it != "404" })
        assertTrue(invalid.read)
        assertTrue(none.invited.isEmpty() && invalid.invited.isEmpty())
    }
}
