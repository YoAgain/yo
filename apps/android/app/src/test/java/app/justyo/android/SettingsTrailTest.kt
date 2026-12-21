package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test

/** Settings' way back: two backs before the page was drawn anew emptied the trail, and the sheet crashed. */
class SettingsTrailTest {
    @Test fun backGoesOnePage() {
        assertEquals(listOf("Profile", "Account"), trailBack(listOf("Profile", "Account", "Security")))
    }

    @Test fun theFirstPageStaysHoweverOftenBackComes() {
        assertEquals(listOf("Profile"), trailBack(trailBack(listOf("Profile", "Appearance"))))
        assertEquals(listOf("Profile"), trailBack(listOf("Profile")))
    }
}
