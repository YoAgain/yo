package app.justyo.android

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import java.io.IOException
import java.nio.ByteBuffer

/** A photo decoded at most [longest] on its longer side, in memory. Android 16 opens no HEIC of several tiles with an odd
 *  side (Android 9 and 13 do), as every iPhone before 1.1 sends a 3:2 photo (2048x1367): that one goes a row less. */
internal fun decodePhoto(bytes: ByteArray, longest: Double): Bitmap {
    fun decode(photo: ByteArray) = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(photo))) { decoder, info, _ ->
        val scale = minOf(1.0, longest / maxOf(info.size.width, info.size.height))
        decoder.setTargetSize((info.size.width * scale).toInt().coerceAtLeast(1),
            (info.size.height * scale).toInt().coerceAtLeast(1))
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
    }
    return try { decode(bytes) } catch (e: IOException) { decode(evenSides(bytes) ?: throw e) }
}

/** A side as it goes; one pixel stays one. */
internal fun evenSide(side: Int) = if (side < 2) side else side and 1.inv()

/** The same HEIC with both sides even, a row and a column less at most; null: no tiled HEIC with an odd side. Its size is
 *  written twice in the `meta` box, as the picture's `ispe` property and in the grid item that lays out the tiles
 *  (ISO/IEC 23008-12, 6.5.3 and 6.6.2.3): both change, or it opens no more than before. */
internal fun evenSides(heic: ByteArray): ByteArray? {
    val file = ByteBuffer.wrap(heic)
    var start = 0
    while (start + 8 <= heic.size && file.getInt(start + 4) != META) {
        val size = file.getInt(start)
        if (size < 8 || size > heic.size - start) return null
        start += size
    }
    if (start + 8 > heic.size) return null
    val size = file.getInt(start)
    if (size < 8 || size > heic.size - start) return null
    val end = start + size
    val out = ByteBuffer.wrap(heic.copyOf())
    // Box size 20, "ispe", version and flags, width, height.
    val pictures = (start + 8..end - 20).filter { file.getInt(it) == 20 && file.getInt(it + 4) == ISPE }
    for (at in pictures) {
        val width = file.getInt(at + 12); val height = file.getInt(at + 16)
        if (width < 2 || height < 2 || (width or height) and 1 == 0) continue
        // Version 0, flags (1: sizes of 32 bits), rows and columns less one, width, height.
        val grid = (start + 8..end - 8).firstOrNull {
            heic[it] == 0.toByte() && when (heic[it + 1].toInt()) {
                0 -> file.getShort(it + 4).toInt() and 0xffff == width && file.getShort(it + 6).toInt() and 0xffff == height
                1 -> it + 12 <= end && file.getInt(it + 4) == width && file.getInt(it + 8) == height
                else -> false
            }
        } ?: continue
        out.putInt(at + 12, width and 1.inv()).putInt(at + 16, height and 1.inv())
        if (heic[grid + 1].toInt() == 0) out.putShort(grid + 4, (width and 1.inv()).toShort()).putShort(grid + 6, (height and 1.inv()).toShort())
        else out.putInt(grid + 4, width and 1.inv()).putInt(grid + 8, height and 1.inv())
        return out.array()
    }
    return null
}

private const val META = 0x6d657461
private const val ISPE = 0x69737065
