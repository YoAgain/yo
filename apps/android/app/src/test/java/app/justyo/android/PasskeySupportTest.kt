package app.justyo.android

import org.junit.Assert.assertEquals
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

    @Test fun waysBackNudgesNameNoPasskeyWhereNoneCanBeMade() {
        assertEquals(R.string.ways_only_this, WaysBack(emptyList(), uniffi.yo.YoBackupStatus.ONLY_THIS_DEVICE, passkeys = true, devices = 1).nudge)
        assertEquals(R.string.ways_only_this_key, WaysBack(emptyList(), uniffi.yo.YoBackupStatus.ONLY_THIS_DEVICE, passkeys = false, devices = 1).nudge)
        assertEquals(R.string.ways_second, WaysBack(emptyList(), uniffi.yo.YoBackupStatus.KEYCHAIN_ONLY, passkeys = true).nudge)
        assertEquals(R.string.ways_second_key, WaysBack(emptyList(), uniffi.yo.YoBackupStatus.KEYCHAIN_ONLY, passkeys = false).nudge)
    }
}
