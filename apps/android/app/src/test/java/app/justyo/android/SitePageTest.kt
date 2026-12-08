package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

/** A site page that opened Yo goes to the browser at its /p/ address; an invite stays in Yo. */
class SitePageTest {
    @Test fun sitePagesGoUnderP() {
        assertEquals("https://justyo.co/p/privacy", sitePageLink("justyo.co", "/privacy", null))
        assertEquals("https://justyo.co/p/legal#terms", sitePageLink("justyo.co", "/legal", "terms"))
        assertEquals("https://justyo.co/p/support", sitePageLink("www.justyo.co", "/Support/", ""))
        for (page in SITE_PAGES) assertEquals("https://justyo.co/p/$page", sitePageLink("JUSTYO.CO", "/$page", null))
    }

    @Test fun invitesAndOthersStay() {
        assertNull(sitePageLink("justyo.co", "/Mia", null))
        assertNull(sitePageLink("justyo.co", "/", null))
        assertNull(sitePageLink("justyo.co", null, null))
        assertNull("already under /p/", sitePageLink("justyo.co", "/p/privacy", null))
        assertNull("a service's page", sitePageLink("justyo.co", "/services/ifttt", null))
        assertNull(sitePageLink("example.com", "/privacy", null))
        assertNull(sitePageLink(null, "/privacy", null))
    }
}
