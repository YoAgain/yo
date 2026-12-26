package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.YoConnection
import uniffi.yo.YoException

/** Settings › Services: catalog parsing, filtering, URL safety, and merging with core connections. */
class ServicesTest {
    private fun connection(
        user: String = "ab12",
        name: String = "IFTTT",
        connected: Boolean = false,
        waiting: Boolean = false,
        refused: Boolean = false,
        ending: Boolean = false,
    ) = YoConnection(user, name, connected, waiting, refused, ending)

    @Test fun connectedWithItsTime() {
        val shown = connectedService(connection(connected = true), 1_765_000_000_000uL)!!
        assertEquals(ConnectedService("ab12", "IFTTT", ConnectedService.Phase.CONNECTED, 1_765_000_000_000L), shown)
        assertNull("not said: no date", connectedService(connection(connected = true), 0uL)!!.sinceMs)
    }

    @Test fun connectIsOnFromYo11() {
        assertTrue("Yo 1.1: a connect link asks (which services there are is the hub's)", SERVICES_CONNECT)
    }

    @Test fun onTheWayInOrOutHasNoDateAndRefusedOrEndedIsNotShown() {
        assertEquals(ConnectedService.Phase.CONNECTING, connectedService(connection(waiting = true), 5uL)!!.phase)
        assertNull(connectedService(connection(waiting = true), 5uL)!!.sinceMs)
        assertEquals(ConnectedService.Phase.DISCONNECTING, connectedService(connection(ending = true), 0uL)!!.phase)
        assertNull(connectedService(connection(refused = true), 0uL))
        assertNull(connectedService(connection(), 0uL))
    }

    @Test fun parsesCatalogAndFiltersTestBotsByDefault() {
        val raw = """
            [
              {"about":"Connects Yo with IFTTT.","bridge":{"help_url":"https://ifttt.ai/yo","return_url":"https://ifttt.com/channels/yo/authorize"},"group":"partner","logo":"/services/ifttt.png?v=1f7f3249","name":"IFTTT"},
              {"about":"Sends back what you send.","bridge":null,"group":"yo","logo":null,"name":"PING"},
              {"about":"Sends back what you send (for tests).","bridge":null,"group":"yo","logo":null,"name":"PINGTEST"},
              {"about":"Thinks for a moment, then answers with a picture.","bridge":null,"group":"yo","logo":null,"name":"YoGPT"}
            ]
        """.trimIndent()

        val release = parseServicesCatalog(raw, includeTests = false)!!
        assertEquals(listOf("IFTTT", "PING", "YoGPT"), release.map { it.name })
        assertEquals("/services/ifttt.png?v=1f7f3249", release[0].logoPath)
        assertEquals("https://ifttt.ai/yo", release[0].connectUrl)
        assertNull(release[1].logoPath)

        val dev = parseServicesCatalog(raw, includeTests = true)!!
        assertEquals(listOf("IFTTT", "PING", "PINGTEST", "YoGPT"), dev.map { it.name })
    }

    @Test fun onlyPagesOfKnownPartnersElseJustyosOwn() {
        fun url(help: String?) = ServiceEntry("IFTTT", bridge = true, help = help).connectUrl
        for (good in listOf("https://ifttt.ai/yo", "https://ifttt.com/yo", "https://justyo.co/p/how-to")) assertEquals(good, url(good))
        for (bad in listOf(null, "", "http://ifttt.ai/yo", "https://evil.example/yo", "https://ifttt.ai.evil.example/yo", "https://ifttt.ai@evil.example/yo",
            "https://evil.example\\@ifttt.ai/yo", "https://ifttt.ai:8443/yo", "https://ifttt.ai/yo?to=evil", "javascript:alert(1)", "yo://services/x/connect",
            "intent://x#Intent;end", "https://ifttt.ai/yo\n")) assertEquals(bad, "https://justyo.co/p/services/ifttt", url(bad))
    }

    @Test fun offlineConnectionsStillAppearWhenCatalogIsEmpty() {
        val conn = ConnectedService("ab12", "IFTTT", ConnectedService.Phase.CONNECTED, 1_765_000_000_000L)
        val offline = bridgeItems(emptyList(), listOf(conn))
        assertEquals(1, offline.size)
        assertEquals("IFTTT", offline[0].entry.name)
        assertEquals(conn, offline[0].connection)

        val catalogEntry = ServiceEntry("IFTTT", "Connects Yo with IFTTT.", bridge = true)
        val merged = bridgeItems(listOf(catalogEntry), listOf(conn))
        assertEquals(1, merged.size)
        assertEquals("Connects Yo with IFTTT.", merged[0].entry.about)
        assertEquals(conn, merged[0].connection)
    }

    private fun entry(name: String, bridge: String = "null", about: String = "x") =
        """{"name":"$name","about":"$about","bridge":$bridge,"logo":null}"""
    private fun parsed(vararg entries: String) = parseServicesCatalog(entries.joinToString(",", "[", "]"), includeTests = false)

    @Test fun oneBadEntryNeverTakesTheOthers() {
        assertEquals(listOf(ServiceEntry("PING", bridge = false)),
            parsed("7", "null", """{"about":"no name","bridge":null}""", """{"name":7,"bridge":null}""",
                """{"name":"PING","about":7,"bridge":null,"new":{"a":[1]}}"""))
    }

    @Test fun aLaterKindIsNoBot() {
        assertNull(parsed(entry("A", bridge = "true"), entry("B", bridge = "\"x\""), """{"name":"C","about":"x"}"""))
    }

    @Test fun nothingInItIsNoCatalog() {
        for (raw in listOf("", "[]", "{}", """{"services":[]}""", "<html>", "[", "[".repeat(100_000),
            "[" + entry("PING") + " ".repeat(MAX_CATALOG) + "]")) {
            assertNull(raw.take(20), parseServicesCatalog(raw, includeTests = true))
        }
    }

    @Test fun onlyPlainNamesOnceAndNotTooMany() {
        // The third is with a Cyrillic letter.
        val odd = parsed(entry("PING"), entry("ping"), entry("РING"), entry("P ING"), entry(""), entry("A".repeat(33)))
        assertEquals(listOf("PING"), odd!!.map { it.name })
        assertEquals(MAX_SERVICES, parsed(*Array(500) { entry("BOT$it") })!!.size)
    }

    @Test fun aboutIsOneShortLine() {
        assertEquals("a b c", brief(" a\n\n b\u202E\u0000c "))
        assertEquals(MAX_ABOUT, brief("😀".repeat(5000)).let { it.codePointCount(0, it.length) })
    }

    @Test fun everyConnectionIsShown() {
        fun connected(user: String, name: String) = ConnectedService(user, name, ConnectedService.Phase.CONNECTED, null)
        val catalog = listOf(ServiceEntry("IFTTT", bridge = true), ServiceEntry("PING", bridge = false))
        // Two of one name (the service's account made anew), one taken out of the catalog, one a bot there now.
        val all = listOf(connected("1", "ifttt"), connected("2", "IFTTT"), connected("3", "GONE"), connected("4", "PING"))
        assertEquals(listOf("1", "2", "3", "4"), bridgeItems(catalog, all).map { it.connection?.user })
    }

    @Test fun aBridgeInReviewIsNotOfferedButShownWhileConnected() {
        fun open(said: String) = parsed(entry("IFTTT", bridge = "{$said}"), entry("PING"))!![0].open
        for (said in listOf("", "\"open\":true")) assertTrue(said, open(said))
        for (said in listOf("\"open\":false", "\"open\":null", "\"open\":\"later\"")) assertFalse(said, open(said))
        val catalog = listOf(ServiceEntry("IFTTT", bridge = true, open = false), ServiceEntry("PING", bridge = false))
        assertEquals("no Connect that leads nowhere", emptyList<BridgeServiceItem>(), bridgeItems(catalog, emptyList()))
        val connected = ConnectedService("1", "IFTTT", ConnectedService.Phase.CONNECTED, null)
        assertEquals(listOf(BridgeServiceItem(catalog[0], connected)), bridgeItems(catalog, listOf(connected)))
    }

    @Test fun picturesOnlyByTheCatalogsPaths() {
        fun url(logo: String?) = ServiceEntry("A", bridge = true, logo = logo).logoPath
        for (good in listOf("/services/ifttt.png?v=1f7f3249", "/services/ping.png")) assertEquals(good, url(good))
        for (bad in listOf(null, "", "//evil.example/a.png", "https://evil.example/a.png", "/services/../a.png", "/a.png",
            "/services/a.svg", "@evil.example/services/a.png", "/services/a.png?u=1", "/services/a.b.png", "/services/a.png\n")) assertNull(bad, url(bad))
    }

    @Test fun aHubFromBeforeTheCatalogIsNoError() {
        val none = catalogAnswer(false) { throw YoException.Refused(404u) }
        assertFalse(none.failed)
        assertNull(none.entries)
        for (error in listOf(YoException.Network("offline"), YoException.Refused(429u), YoException.Refused(503u))) {
            assertTrue("$error", catalogAnswer(false) { throw error }.failed)
        }
        catalogAnswer(false) { "[]".toByteArray() }.let { assertFalse("a hub without services", it.failed); assertNull(it.entries) }
        assertTrue("not a catalog", catalogAnswer(false) { "<html>".toByteArray() }.failed)
        val there = catalogAnswer(false) { "[${entry("PING")}]".toByteArray() }
        assertEquals(listOf("PING"), there.entries!!.map { it.name })
        assertFalse(there.failed)
    }

    @Test fun askedAtMostOnceAnHour() {
        assertTrue(catalogFresh(at = 1_000, now = 1_000)); assertTrue(catalogFresh(at = 0, now = 3_599_999))
        assertFalse(catalogFresh(at = 0, now = 3_600_000))
        assertFalse("the clock set back", catalogFresh(at = 5_000, now = 1_000))
    }
}
