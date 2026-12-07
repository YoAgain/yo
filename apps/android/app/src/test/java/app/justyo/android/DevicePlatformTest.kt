package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test

/** Yo-App headers map to the device list's platform names, including Apple Watch and Wear OS. */
class DevicePlatformTest {
    @Test fun phonesAndWatches() {
        assertEquals(R.string.settings_md_android, devicePlatform("android/202612062100"))
        assertEquals(R.string.settings_md_iphone, devicePlatform("ios/202612062100"))
        assertEquals(R.string.settings_md_apple_watch, devicePlatform("watchos/202612062100"))
        assertEquals(R.string.settings_md_apple_watch, devicePlatform("watch/202612062100"))
        assertEquals(R.string.settings_md_apple_watch, devicePlatform("WatchOS/1"))
        assertEquals(R.string.settings_md_wear_os, devicePlatform("wearos/202612062100"))
        assertEquals(R.string.settings_md_wear_os, devicePlatform("WearOS/1"))
    }

    @Test fun desktopAndUnknown() {
        assertEquals(R.string.settings_md_linux, devicePlatform("linux/202612062100"))
        assertEquals(R.string.settings_md_computer, devicePlatform("yogpt/202612062100"))
        assertEquals(R.string.settings_md_computer, devicePlatform("macos/1"))
        assertEquals(R.string.settings_md_computer, devicePlatform(""))
    }
}
