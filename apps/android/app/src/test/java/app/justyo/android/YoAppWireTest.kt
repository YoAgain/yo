package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

/** Yo-App on the wire (spec 4.1): release builds tag the version with the install source, debug builds keep none. */
class YoAppWireTest {
    @Test fun releaseVersionCarriesTheInstallSource() {
        assertEquals("yo/android/202612061200 1.0.3+play", yoAppWire("android/202612061200", "1.0.3", "play"))
        assertEquals("yo/android/202612061200 1.0.3+fdroid", yoAppWire("android/202612061200", "1.0.3", "fdroid"))
        assertEquals("yo/android/202612061200 1.0.3+github", yoAppWire("android/202612061200", "1.0.3", "github"))
        assertEquals("yo/android/202612061200 1.0.0-RC36+fdroid", yoAppWire("android/202612061200", "1.0.0-RC36", "fdroid"))
    }

    @Test fun noVersionStaysUnchanged() {
        assertEquals("yo/android/0202612061200", yoAppWire("android/0202612061200", "", "play"))
        assertEquals("yo/android/0202612061200", yoAppWire("android/0202612061200", "", "fdroid"))
        assertEquals("yo/android/202612061200 1.0.3", yoAppWire("android/202612061200", "1.0.3", ""))
    }

    @Test fun versionStaysWithinTheHubs32CharLimit() {
        val fits = "1".repeat(25)
        assertEquals("yo/android/1 $fits+fdroid", yoAppWire("android/1", fits, "fdroid"))
        val tooLong = "1".repeat(26)
        assertEquals("yo/android/1 $tooLong", yoAppWire("android/1", tooLong, "fdroid"))
    }

    @Test fun flavorSetsBuildConfigSource() {
        if (BuildConfig.FLOSS) assertTrue(BuildConfig.SOURCE in setOf("fdroid", "github"))
        else assertEquals("play", BuildConfig.SOURCE)
    }
}
