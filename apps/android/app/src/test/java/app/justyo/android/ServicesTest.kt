package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.YoConnection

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
        assertEquals("https://api.justyo.app/services/ifttt.png?v=1f7f3249", release[0].logoUrl)
        assertEquals("https://ifttt.ai/yo", release[0].connectUrl)
        assertNull(release[1].logoUrl)

        val dev = parseServicesCatalog(raw, includeTests = true)!!
        assertEquals(listOf("IFTTT", "PING", "PINGTEST", "YoGPT"), dev.map { it.name })
    }

    @Test fun unsafeBridgeUrlsFallBackToServicePage() {
        val noHelp = ServiceEntry("IFTTT", "partner", "desc", ServiceBridge(null, null), null)
        assertEquals("https://justyo.co/p/services/ifttt", noHelp.connectUrl)

        val unsafe = ServiceEntry("IFTTT", "partner", "desc", ServiceBridge("http://ifttt.ai/yo", null), "//evil.example/a.png")
        assertEquals("https://justyo.co/p/services/ifttt", unsafe.connectUrl)
        assertNull(unsafe.logoUrl)
    }

    @Test fun offlineConnectionsStillAppearWhenCatalogIsEmpty() {
        val conn = ConnectedService("ab12", "IFTTT", ConnectedService.Phase.CONNECTED, 1_765_000_000_000L)
        val offline = bridgeItems(emptyList(), listOf(conn))
        assertEquals(1, offline.size)
        assertEquals("IFTTT", offline[0].entry.name)
        assertEquals(conn, offline[0].connection)

        val catalogEntry = ServiceEntry("IFTTT", "partner", "Connects Yo with IFTTT.", ServiceBridge("https://ifttt.ai/yo", null), "/services/ifttt.png")
        val merged = bridgeItems(listOf(catalogEntry), listOf(conn))
        assertEquals(1, merged.size)
        assertEquals("Connects Yo with IFTTT.", merged[0].entry.about)
        assertEquals(conn, merged[0].connection)
    }
}
