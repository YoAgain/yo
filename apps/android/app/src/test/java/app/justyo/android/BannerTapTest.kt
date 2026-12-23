package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test

class BannerTapTest {
    private fun tap(banner: String?): List<String> {
        val did = mutableListOf<String>()
        bannerTap(banner, "Clock", { did += "reconnect" }, { did += "date" }, { did += "retry" })
        return did
    }

    @Test fun fadingOutItDoesNothing() = assertEquals(emptyList<String>(), tap(null))

    @Test fun eachWordHasItsOwn() {
        assertEquals(listOf("reconnect"), tap("Offline"))
        assertEquals(listOf("date"), tap("Clock"))
        assertEquals(listOf("retry"), tap("Waiting to Send"))
    }
}
