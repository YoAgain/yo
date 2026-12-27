package app.justyo.android

import java.io.File
import java.io.InputStream
import java.nio.ByteBuffer
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** A file encrypted piece by piece (AES-256-GCM), however large, under a [key][KEY] of its own that nothing else is ever
 *  encrypted with: so the pieces' numbers are their nonces, and the last one is marked, or a file cut short would pass for whole. */
internal object SealedCopy {
    const val KEY = 32
    private const val PIECE = 1 shl 20
    private fun cipher(mode: Int, key: ByteArray, number: Int, last: Boolean) = Cipher.getInstance("AES/GCM/NoPadding").apply {
        val nonce = ByteBuffer.allocate(12).putInt(if (last) 1 else 0).putInt(0).putInt(number).array()
        init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
    }
    private fun pieces(from: InputStream, size: Int, each: (ByteArray, Int, Boolean) -> Unit) {
        var piece = from.readNBytes(size)
        var number = 0
        while (true) {
            val next = if (piece.size < size) ByteArray(0) else from.readNBytes(size)
            each(piece, number++, next.isEmpty())
            if (next.isEmpty()) return
            piece = next
        }
    }
    /** On the disk for good once this returns. */
    fun write(from: InputStream, to: File, key: ByteArray) = java.io.FileOutputStream(to).use { out ->
        pieces(from, PIECE) { piece, number, last -> out.write(cipher(Cipher.ENCRYPT_MODE, key, number, last).doFinal(piece)) }
        out.fd.sync()
    }
    /** Throws where a byte of it is not as it was written. */
    fun read(from: File, to: File, key: ByteArray) = from.inputStream().use { sealed -> to.outputStream().use { out ->
        pieces(sealed, PIECE + 16) { piece, number, last -> out.write(cipher(Cipher.DECRYPT_MODE, key, number, last).doFinal(piece)) }
    } }
}
