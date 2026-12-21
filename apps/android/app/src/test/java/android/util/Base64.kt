package android.util

/** In place of the platform's stub, which only throws. */
object Base64 {
    @JvmStatic fun encodeToString(data: ByteArray, flags: Int): String = java.util.Base64.getEncoder().encodeToString(data)
    @JvmStatic fun decode(text: String, flags: Int): ByteArray = java.util.Base64.getDecoder().decode(text)
}
