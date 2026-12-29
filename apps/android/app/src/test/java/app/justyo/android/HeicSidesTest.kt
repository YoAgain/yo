package app.justyo.android

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.nio.ByteBuffer

/** odd-2048x1367.heic: four coloured quarters, encoded in the iPhone Simulator as the app before 1.1 does. That Android
 *  opens it, in its size and colours: PhotosOnDevice (androidTest). */
class HeicSidesTest {
    private val odd = javaClass.getResourceAsStream("/photos/odd-2048x1367.heic")!!.readBytes()

    @Test fun bothPlacesThatSayTheSizeAreMadeEven() {
        val even = evenSides(odd)!!
        assertEquals(odd.size, even.size)
        val changed = odd.indices.filter { odd[it] != even[it] }
        assertEquals("a row less, said twice", 2, changed.size)
        val sides = changed.map { ByteBuffer.wrap(even).getShort(it - 1).toInt() }
        assertEquals(listOf(1366, 1366), sides)
    }

    @Test fun nothingElseIsTouched() {
        assertNull("even already", evenSides(evenSides(odd)!!))
        assertNull(evenSides(ByteArray(0)))
        assertNull("a JPEG", evenSides(byteArrayOf(-1, -40, -1, -32, 0, 16, 0x4a, 0x46, 0x49, 0x46, 0, 1)))
        for (cut in listOf(7, 24, 31, 600, 1025)) evenSides(odd.copyOf(cut))
        val before = odd.copyOf()
        evenSides(odd)
        assertArrayEquals(before, odd)
    }
}
