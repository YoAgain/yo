package app.justyo.android

import android.Manifest
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.google.zxing.*
import com.google.zxing.common.HybridBinarizer
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/** Camera analysis owns one bounded frame at a time; never logs or saves the scanned data. */
/** A scanned code: its text, and the bytes it holds (a safety code is binary, read from the byte segments). */
internal class ScannedQr(val text: String,val bytes: ByteArray)

internal fun scanned(result: com.google.zxing.Result): ScannedQr {
    @Suppress("UNCHECKED_CAST")
    val segments=result.resultMetadata?.get(ResultMetadataType.BYTE_SEGMENTS) as? List<ByteArray>
    return ScannedQr(result.text,segments?.fold(byteArrayOf()) { all,part -> all+part } ?: result.text.toByteArray(Charsets.ISO_8859_1))
}

/** The QR code in a camera frame (its luminance plane); throws NotFoundException where there is none. */
internal fun readQr(image: ImageProxy): com.google.zxing.Result {
    val plane=image.planes.first();val width=image.width;val height=image.height
    val data=ByteArray(width*height);val buffer=plane.buffer
    // The luminance plane is packed (a pixel stride of 1), so a row is copied at once.
    if(plane.pixelStride==1) for(row in 0 until height) { buffer.position(row*plane.rowStride);buffer.get(data,row*width,width) }
    else for(row in 0 until height) for(col in 0 until width) data[row*width+col]=buffer.get(row*plane.rowStride+col*plane.pixelStride)
    return readQr(data,width,height)
}

/** A large frame that gives no code is read once more at half its size: that evens out the noise of a dark room and the
 *  reflections on a screen, which the large one trips over; far away, in the sun or moving, the large one reads more. */
internal fun readQr(data: ByteArray,width: Int,height: Int,halved: Boolean=width*height>640*480): com.google.zxing.Result {
    fun read(data: ByteArray,width: Int,height: Int): com.google.zxing.Result {
        val source=PlanarYUVLuminanceSource(data,width,height,0,0,width,height,false)
        return MultiFormatReader().decode(BinaryBitmap(HybridBinarizer(source)),mapOf(DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE)))
    }
    try { return read(data,width,height) } catch(e: ReaderException) { if(!halved) throw e }
    val w=width/2;val h=height/2;val half=ByteArray(w*h)
    for(y in 0 until h) for(x in 0 until w) {
        val i=2*y*width+2*x
        half[y*w+x]=(((data[i].toInt() and 255)+(data[i+1].toInt() and 255)+(data[i+width].toInt() and 255)+(data[i+width+1].toInt() and 255))/4).toByte()
    }
    return read(half,w,h)
}

/** `title`, `cancel`, `denied`, `unavailable`: Settings' own words (#39); the sign-in's scanner keeps the core's English. */
@Composable internal fun QrScanner(onClose: ()->Unit,onCode: (ScannedQr)->Unit,title: String=stringResource(R.string.scan_qr), // l10n: core
    cancel: String=stringResource(R.string.ui_cancel), // l10n: core
    denied: String=stringResource(R.string.camera_permission_needed), // l10n: core
    unavailable: String=stringResource(R.string.camera_unavailable)) { // l10n: core
    Dialog(onDismissRequest=onClose,properties=DialogProperties(usePlatformDefaultWidth=false)) {
        Surface(Modifier.fillMaxSize()) {
            Column(Modifier.fillMaxSize().safeDrawingPadding()) {
                Row(Modifier.fillMaxWidth().padding(16.dp),horizontalArrangement=Arrangement.SpaceBetween) {
                    Text(title,style=MaterialTheme.typography.titleLarge)
                    TextButton(onClick=onClose){Text(cancel)}
                }
                QrCamera(Modifier.fillMaxWidth().weight(1f), denied, unavailable, onCode = onCode)
            }
        }
    }
}

@Composable internal fun QrCamera(modifier: Modifier, denied: String, unavailable: String, continuous: Boolean = false, onCode: (ScannedQr) -> Unit) {
    val context=LocalContext.current
    val owner=LocalLifecycleOwner.current
    var granted by remember { mutableStateOf(ContextCompat.checkSelfPermission(context,Manifest.permission.CAMERA)==PackageManager.PERMISSION_GRANTED) }
    var failed by remember { mutableStateOf(false) }
    val request=rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted=it }
    LaunchedEffect(Unit) { if(!granted) request.launch(Manifest.permission.CAMERA) }
    val deliver by rememberUpdatedState(onCode)
    // A texture, not a surface: in a half sheet the preview stays inside its card (a surface drew over the sheet's top).
    val preview=remember { PreviewView(context).apply { implementationMode = PreviewView.ImplementationMode.COMPATIBLE } }
    DisposableEffect(granted, owner, continuous) {
        val executor=Executors.newSingleThreadExecutor()
        val disposed=AtomicBoolean(false)
        val completed=AtomicBoolean(false)
        val display=Preview.Builder().build().also { it.surfaceProvider=preview.surfaceProvider }
        // At CameraX's 640 × 480 a friend's code on their phone read only from a hand's width away.
        val analysis=ImageAnalysis.Builder().setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setResolutionSelector(ResolutionSelector.Builder().setResolutionStrategy(ResolutionStrategy(
                android.util.Size(1280,960),ResolutionStrategy.FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER)).build()).build()
        val main=ContextCompat.getMainExecutor(context)
        val future=ProcessCameraProvider.getInstance(context)
        var provider: ProcessCameraProvider?=null
        if(granted) {
            val sightings = CodeSightings()
            var lastScan=0L
            analysis.setAnalyzer(executor) { image ->
                try {
                    if(disposed.get() || completed.get()) return@setAnalyzer
                    val now=android.os.SystemClock.elapsedRealtime()
                    if(now-lastScan<100) return@setAnalyzer
                    lastScan=now
                    val code=scanned(readQr(image))
                    val fresh = if (continuous) sightings.sighted(listOf(code.text), now, true) != null
                        else completed.compareAndSet(false, true)
                    if (fresh) main.execute { if (!disposed.get()) deliver(code) }

                } catch(_: NotFoundException) { /* Next frame. */ }
                catch(_: Exception) { /* A malformed QR never stops camera analysis. */ }
                finally { image.close() }
            }
            future.addListener({
                if(!disposed.get()) try { provider=future.get();provider?.bindToLifecycle(owner,CameraSelector.DEFAULT_BACK_CAMERA,display,analysis) }
                catch(_: Exception) { failed=true }
            },main)
        }
        onDispose { disposed.set(true);analysis.clearAnalyzer();provider?.unbind(display,analysis);executor.shutdown() }
    }
    if (granted && !failed) AndroidView(factory = { preview }, modifier = modifier.clipToBounds())
    else Text(if (failed) unavailable else denied, Modifier.padding(24.dp))
}
