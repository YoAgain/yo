package app.justyo.android

import android.graphics.Bitmap
import android.graphics.ImageDecoder
import java.nio.ByteBuffer

/** A photo decoded at most [longest] on its longer side, in memory. */
internal fun decodePhoto(bytes: ByteArray, longest: Double): Bitmap {
    fun decode(photo: ByteArray) = ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(photo))) { decoder, info, _ ->
        val scale = minOf(1.0, longest / maxOf(info.size.width, info.size.height))
        decoder.setTargetSize((info.size.width * scale).toInt().coerceAtLeast(1),
            (info.size.height * scale).toInt().coerceAtLeast(1))
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
    }
    return decode(bytes)
}

internal fun evenSides(heic: ByteArray): ByteArray? = null.takeIf { heic.isEmpty() }
