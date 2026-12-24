package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

/** The own code's link and what an invite keeps of it: the name, and the mark of the account key if it has one. */
class InviteCodeTest {
    private val mark = "AbCdEfGhIjKlMnOpQr-_12"

    @Test fun theMarkGoesWithTheName() {
        val invite = inviteOf("Anna", "k=$mark")
        assertEquals("Anna" to mark, invitedName(invite) to invitedMark(invite))
    }

    @Test fun aCodeOfBeforeAndAnyOtherFragmentIsTheNameAlone() {
        for (other in listOf(null, "", "terms", "k=", "k=short", "k=$mark" + "x", "x=$mark", "k=AbCdEfGhIjKlMnOpQr/+12")) {
            val invite = inviteOf("Anna", other)
            assertEquals("$other", "Anna", invite)
            assertNull("$other", invitedMark(invite))
        }
    }
}
