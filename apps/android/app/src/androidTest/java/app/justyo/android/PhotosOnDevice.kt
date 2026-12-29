package app.justyo.android

import android.app.Activity
import android.app.Instrumentation
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.net.Uri
import android.os.Bundle
import kotlinx.coroutines.runBlocking
import java.io.File
import kotlin.math.abs

/** What a photo is once Android's own decoders and encoders had it: the screen shows none of it, the viewer lets no
 *  picture of itself be taken. On an emulator or phone, without any test library:
 *    ./gradlew :app:installPlayDebug :app:installPlayDebugAndroidTest
 *    adb shell am instrument -w app.justyo.android.dev.test/app.justyo.android.PhotosOnDevice
 *  Ends with "failed=0", each photo a line before it. */
class PhotosOnDevice : Instrumentation() {
    private val lines = mutableListOf<String>()
    private var failed = 0

    override fun onCreate(arguments: Bundle?) { super.onCreate(arguments); start() }

    override fun onStart() {
        // From an iPhone before 1.1, and from one since.
        for ((name, width, height) in listOf(Triple("odd-2048x1367", 2048, 1366), Triple("odd-1367x2048", 1366, 2048), Triple("even-2048x1366", 2048, 1366))) {
            check(name) {
                val bytes = context.assets.open("$name.heic").use { it.readBytes() }
                quarters(decodePhoto(bytes, 2048.0), width, height)
                val small = checkNotNull(mediaThumbnail(bytes, false)) { "no thumbnail" }
                quarters(BitmapFactory.decodeByteArray(small, 0, small.size), 0, 0)
            }
        }
        // This phone's own, from a picture of each shape: what goes has even sides and opens here again.
        for ((width, height) in listOf(3000 to 2001, 2001 to 3000, 1201 to 801, 401 to 301, 1600 to 1200)) {
            check("own ${width}x$height") {
                val file = File(targetContext.cacheDir, "own.png")
                val made = try {
                    file.outputStream().use { drawn(width, height).compress(Bitmap.CompressFormat.PNG, 100, it) }
                    runBlocking { MediaFiles.photo(targetContext, Uri.fromFile(file)) }
                } finally { file.delete() }
                targetContext.getExternalFilesDir("photos")?.let { File(it, "own-${width}x$height.${if (made.heic) "heic" else "jpg"}").writeBytes(made.bytes) }
                check(made.width % 2 == 0 && made.height % 2 == 0) { "goes as ${made.width}x${made.height}, HEIC ${made.heic}" }
                quarters(decodePhoto(made.bytes, 2048.0), made.width, made.height) + ", HEIC ${made.heic}"
            }
        }
        // And a video with odd sides, as VP9 allows; small, an emulator encodes HEVC up to 512x512 only.
        for (name in listOf("video-401x301")) {
            check("own $name") {
                val file = File(targetContext.cacheDir, "own.webm")
                val made = try {
                    context.assets.open("$name.webm").use { from -> file.outputStream().use { from.copyTo(it) } }
                    runBlocking { MediaFiles.video(targetContext, Uri.fromFile(file)) }
                } finally { file.delete() }
                targetContext.getExternalFilesDir("photos")?.let { File(it, "own-$name.mp4").writeBytes(made.bytes) }
                check(made.width % 2 == 0 && made.height % 2 == 0) { "goes as ${made.width}x${made.height}" }
                val small = checkNotNull(mediaThumbnail(made.bytes, true)) { "no picture of it" }
                "${made.width}x${made.height}, " + quarters(BitmapFactory.decodeByteArray(small, 0, small.size), 0, 0)
            }
        }
        val result = Bundle()
        result.putString(REPORT_KEY_STREAMRESULT, lines.joinToString("\n", "\n", "\nfailed=$failed\n"))
        finish(if (failed == 0) Activity.RESULT_OK else Activity.RESULT_CANCELED, result)
    }

    private fun check(name: String, work: () -> String) {
        lines += try { "ok     $name: ${work()}" } catch (e: Exception) { failed++; "FAILED $name: $e" }
    }

    private val colours = listOf(Color.BLUE, Color.YELLOW, Color.RED, Color.GREEN)  // top left, top right, bottom left, bottom right

    private fun drawn(width: Int, height: Int): Bitmap {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        for ((i, colour) in colours.withIndex()) {
            val left = i % 2 * width / 2f; val top = i / 2 * height / 2f
            canvas.drawRect(left, top, left + width / 2f, top + height / 2f, Paint().apply { color = colour })
        }
        return bitmap
    }

    /** Its size (0: any; a row or column more where Android opens it as it is), and the colour in the middle of each quarter. */
    private fun quarters(photo: Bitmap, width: Int, height: Int): String {
        val size = "${photo.width}x${photo.height}"
        check(width == 0 || photo.width - width in 0..1 && photo.height - height in 0..1) { "$size, not ${width}x$height" }
        val seen = colours.indices.map { photo.getPixel(photo.width * (1 + 2 * (it % 2)) / 4, photo.height * (1 + 2 * (it / 2)) / 4) }
        for ((is_, should) in seen.zip(colours)) {
            val off = maxOf(abs(Color.red(is_) - Color.red(should)), abs(Color.green(is_) - Color.green(should)), abs(Color.blue(is_) - Color.blue(should)))
            check(off <= 40) { "$size, colours ${seen.map(Integer::toHexString)}" }
        }
        return "$size, colours right"
    }
}
