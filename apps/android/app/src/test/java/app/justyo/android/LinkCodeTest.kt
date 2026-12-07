package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.isLinkCode

/** Both link code versions are read by the core (v2's where the hub keeps vaults), so every scanner takes either; the
 *  prefix only as written on the wire. */
class LinkCodeTest {
    private val id = "AQEBAQEBAQEBAQEBAQEBAQ" // 16 bytes, base64url
    private val key = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI" // 32 bytes

    @Test fun bothVersionsAreLinkCodes() {
        assertTrue(isLinkCode("yo-link:$id.$key") && isLinkCode("yo-link2:$id.$key"))
        assertFalse(parseLinkOffer("yo-link:$id.$key")!!.pq)
        assertTrue(parseLinkOffer("yo-link2:$id.$key")!!.pq)
        assertNotNull(parseLinkOffer(" yo-link2:$id.$key\n"))
    }

    @Test fun anythingElseIsNot() {
        assertTrue(isLinkCode("yo-link:nonsense"))
        assertNull(parseLinkOffer("yo-link:nonsense"))
        assertFalse(isLinkCode("YO-LINK2:$id.$key"))
        assertNull(parseLinkOffer("YO-LINK2:$id.$key"))
        assertFalse(isLinkCode("yo-link3:$id.$key"))
        assertFalse(isLinkCode("yo-linker:abc.def"))
        assertFalse(isLinkCode("https://justyo.co/Mia"))
        assertFalse(isLinkCode(""))
    }
}
