package app.justyo.android

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Passkeys are offered only where the phone has a credential provider. */
class PasskeySupportTest {
    @Test fun playAlwaysOffersThem() {
        for (sdk in 33..37) assertTrue("play, API $sdk", passkeysOffered(floss = false, sdk = sdk))
    }

    @Test fun fDroidOffersThemFromAndroid14() {
        assertFalse("floss, API 33: no provider without Google's library", passkeysOffered(floss = true, sdk = 33))
        for (sdk in 34..37) assertTrue("floss, API $sdk: the system's provider", passkeysOffered(floss = true, sdk = sdk))
    }
}
