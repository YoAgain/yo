package app.justyo.android

import com.google.zxing.ReaderException
import java.util.zip.GZIPInputStream
import org.junit.Assert.*
import org.junit.Test

/** Cuts of simulated camera frames (luminance only, a made-up code) that only one of the two sizes reads. */
class QrFrameTest {
    private val code = "https://justyo.co/SOMEBODY#k=AbCdEfGhIjKlMnOpQrStUv"
    private fun frame(name: String, side: Int) = javaClass.getResourceAsStream("/codes/$name-$side.gz")!!.use { GZIPInputStream(it).readBytes() }
        .also { assertEquals(side * side, it.size) }
    private fun read(name: String, side: Int, halved: Boolean) =
        try { readQr(frame(name, side), side, side, halved).text } catch (_: ReaderException) { null }

    @Test fun aCodeInTheDarkOrUnderReflectionsIsReadAtHalfTheSize() {
        for ((name, side) in listOf("bar" to 288, "mirror" to 288)) {
            assertNull(name, read(name, side, halved = false))
            assertEquals(name, code, read(name, side, halved = true))
        }
    }

    @Test fun aCodeFarAwayMovingOrInTheSunIsReadAtTheFullSize() {
        for ((name, side) in listOf("far" to 208, "bus" to 288, "sun" to 304)) assertEquals(name, code, read(name, side, halved = false))
    }

    @Test fun aFrameWithoutACodeGivesNone() {
        assertNull(ByteArray(1280 * 960) { 90 }.let { try { readQr(it, 1280, 960).text } catch (_: ReaderException) { null } })
    }
}
