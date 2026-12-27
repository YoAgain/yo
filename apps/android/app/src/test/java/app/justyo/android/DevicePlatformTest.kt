package app.justyo.android

import org.junit.Assert.assertEquals
import org.junit.Test
import uniffi.yo.YoDevice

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

    /** Two computers in one list are told apart, one alone or named is not touched. */
    @Test fun devicesNamedTheSameAreKnown() {
        fun device(number: Int, name: String?) = YoDevice(number.toUByte(), 0uL, 0uL, "cli/1", name)
        val devices = listOf(device(1, null), device(2, null), device(3, "Work"), device(4, "Phone"), device(5, "work "))
        val called = { d: YoDevice -> d.name ?: "Computer" }
        assertEquals(setOf(1, 2, 3, 5), sameNamed(devices, called).map { it.toInt() }.toSet())
        assertEquals(emptySet<UByte>(), sameNamed(devices.drop(1).take(3), called))
    }

    @Test fun desktopAndUnknown() {
        assertEquals(R.string.settings_md_linux, devicePlatform("linux/202612062100"))
        assertEquals(R.string.settings_md_computer, devicePlatform("yogpt/202612062100"))
        assertEquals(R.string.settings_md_computer, devicePlatform("macos/1"))
        assertEquals(R.string.settings_md_computer, devicePlatform(""))
    }
}
