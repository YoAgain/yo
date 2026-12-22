package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.oy.HttpTransport
import uniffi.oy.Header
import uniffi.oy.HttpResult
import uniffi.yo.*

/** The app's own rules and the binding itself; the core's rules are tested in Rust. */
class CoreContractTest {
    @Test fun utf8LimitsNeverSplitAnEmoji() {
        assertEquals("Yo", utf8Limit("Yo🌈", 5))
        assertEquals("Yo🌈", utf8Limit("Yo🌈!", 6))
        assertEquals("", utf8Limit("🌈", 3))
        assertEquals("é", utf8Limit("éé", 3))
    }

    @Test fun rustCallsKotlinTransportAndReturnsTypedError() {
        val transport = object : HttpTransport {
            override fun request(method: String, path: String, headers: List<Header>, body: ByteArray): HttpResult {
                assertTrue(path.startsWith("/v1/"))
                return HttpResult(429u, byteArrayOf(), null, emptyList())
            }
            override fun opened(method: String, path: String, status: UShort) {}
        }
        try { usernameFree(transport, "ExampleName"); fail("Expected 429") }
        catch (error: YoException.Refused) { assertEquals(429, error.status.toInt()) }
    }

    @Test fun barTitlesComeFromTheCore() {
        val mia = Friend(name = "Mia", color = 0, user = "u")
        assertEquals("Yo Request from Mia", rowTitle(null, mia.copy(request = true)))
        assertEquals("#Hey", rowTitle(null, Friend(name = "Hey", color = 0, group = "g")))
        assertEquals("Mia", rowTitle(null, mia))
    }

    /** The Yos of before a restart and the bars' names go in one call: as one call each. */
    @Test fun manyChangesInOneCallAreAsOneEach() {
        val group = List(300) { n -> ListChange.Received(if (n % 3 == 0) "g" else "a", ListKind.YO, "$n", "u${n % 5}".takeIf { n % 3 == 0 }) }
        val changes = listOf(ListChange.SenderNamed("u0", "MIA")) + group +
            ListChange.MediaChanged("g", listOf(ListKind.PHOTO)) + ListChange.MediaSender("g", "u1") + ListChange.SenderNamed("u3", "TOM")
        val friends = listOf(ListFriend("a", "A", false, false), ListFriend("g", "G", false, true))
        val one = YoList().apply { friends(0u, friends) }
        changes.forEach { when (it) {
            is ListChange.Received -> one.received(5u, it.id, it.kind, it.token, it.sender)
            is ListChange.SenderNamed -> one.senderNamed(5u, it.user, it.name)
            is ListChange.MediaChanged -> one.mediaChanged(5u, it.id, it.kinds)
            is ListChange.MediaSender -> one.mediaSender(5u, it.id, it.user)
        } }
        val all = YoList().apply { friends(0u, friends) }.all(5u, changes)
        assertEquals(one.tick(5u), all)
        assertEquals(200u, all.rows.first { it.id == "a" }.yoTotal)
    }

    /** A Japanese keyboard's full-width letters keep the name (on the device kana too, through ICU). */
    @Test fun fullWidthLettersReadAsLatin() {
        assertEquals("ping", uniffi.yo.usernameCanonical(latinName("ｐｉｎｇ")))
        assertEquals("Mia", latinName("Mia"))
    }
}
