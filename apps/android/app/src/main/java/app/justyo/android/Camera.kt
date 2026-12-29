package app.justyo.android

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.util.Log
import android.view.Surface
import android.view.OrientationEventListener
import androidx.camera.core.MirrorMode
import androidx.camera.core.Camera
import androidx.camera.core.CameraInfo
import androidx.camera.core.CameraSelector
import androidx.camera.core.CameraState
import androidx.camera.core.ImageCapture
import androidx.camera.core.ImageCaptureException
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.core.SessionConfig
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.heifwriter.HeifWriter
import androidx.camera.video.FileOutputOptions
import androidx.camera.video.Quality
import androidx.camera.video.QualitySelector
import androidx.camera.video.Recorder
import androidx.camera.video.Recording
import androidx.camera.video.VideoCapture
import androidx.camera.video.VideoRecordEvent
import androidx.camera.view.PreviewView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import uniffi.yo.productRecordZoom
import uniffi.yo.productCameraZoomChoices
import uniffi.yo.productCameraZoomNext
import androidx.core.content.ContextCompat
import androidx.core.net.toUri
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import kotlinx.coroutines.*
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.UUID
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.Clock
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.effect.Presentation
import androidx.media3.common.audio.ChannelMixingAudioProcessor
import androidx.media3.common.audio.ChannelMixingMatrix
import androidx.media3.common.audio.SonicAudioProcessor
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import kotlin.math.roundToInt
import androidx.media3.transformer.*

class YoCamera(private val context: Context) {
    private var provider: ProcessCameraProvider? = null
    private var camera: Camera? = null
    private var image: ImageCapture? = null
    private var video: VideoCapture<Recorder>? = null
    private var recording: Recording? = null
    /** The invite names of the Yo codes in view (other QR codes left out), on the main thread; never while filming. */
    var codes: ((List<String>) -> Unit)? = null
    private var codeReader: java.util.concurrent.ExecutorService? = null
    @Volatile private var filming = false
    private var binding = 0
    private var previewView: PreviewView? = null
    private var physicalRotation: Int? = null
    private val orientation = object : OrientationEventListener(context) {
        override fun onOrientationChanged(degrees: Int) {
            if (degrees == ORIENTATION_UNKNOWN) return
            physicalRotation = when (degrees) {
                in 45..134 -> Surface.ROTATION_270
                in 135..224 -> Surface.ROTATION_180
                in 225..314 -> Surface.ROTATION_90
                else -> Surface.ROTATION_0
            }
        }
    }
    var front = false
        private set
    var zoom by mutableFloatStateOf(1f)
        private set
    /** The zoom button's choices (the core's rule: 1, the ultra wide when the camera goes below 1, 2), as iOS. */
    var zoomChoices by mutableStateOf(listOf(1.0))
        private set
    fun bind(owner: LifecycleOwner, view: PreviewView, failed: (String) -> Unit) {
        val request = ++binding
        previewView = view
        orientation.enable()
        image = null
        video = null
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener({
            if (request != binding) return@addListener
            try {
                val p=future.get(); provider=p; p.unbindAll()
                val preferred = if (front) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA
                if (!p.hasCamera(preferred)) front = !front
                val selector = if (front) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA
                val rotation = view.display?.rotation ?: Surface.ROTATION_0
                val preview = Preview.Builder().setTargetRotation(rotation).build().also { it.surfaceProvider = view.surfaceProvider }
                val photo = ImageCapture.Builder().setTargetRotation(rotation)
                    .setCaptureMode(ImageCapture.CAPTURE_MODE_MINIMIZE_LATENCY).build()
                val recorder = Recorder.Builder()
                    .setQualitySelector(QualitySelector.from(Quality.HD, androidx.camera.video.FallbackStrategy.lowerQualityOrHigherThan(Quality.HD)))
                    .setTargetAudioChannelCount(2)
                    .setTargetAudioEncodingBitRate(128_000)
                    .build()
                val movie = VideoCapture.Builder(recorder).setTargetRotation(rotation)
                    .setMirrorMode(MirrorMode.MIRROR_MODE_ON_FRONT_ONLY).build()
                camera?.cameraInfo?.run { zoomState.removeObservers(owner); cameraState.removeObservers(owner) }
                // QR codes are read only where the camera runs all four use cases; preview and video then share a
                // stream, and the codes' own is the first to get smaller (photos and videos come first). In large
                // frames where that works, then in small ones, else not at all.
                val info = p.getCameraInfo(selector)
                var bound: Camera? = null
                for (size in if (front in smallCodes) listOf(SmallCodes) else listOf(LargeCodes, SmallCodes)) {
                    val codes = codeAnalysis(info, size)
                    val all = runCatching { info.isSessionConfigSupported(SessionConfig(listOf(preview,photo,movie,codes))) }
                    if (!all.getOrDefault(false)) continue
                    try { bound = p.bindToLifecycle(owner,selector,preview,photo,movie,codes) }
                    catch (_: IllegalArgumentException) { p.unbindAll(); continue }
                    if (size == LargeCodes) watchPicture(owner, view, request, bound, failed)
                    break
                }
                camera = bound ?: p.bindToLifecycle(owner,selector,preview,photo,movie)
                image=photo; video=movie; zoom=1f; heldZoomStart=null
                // The range is known once the camera runs: the choices follow it.
                camera?.cameraInfo?.zoomState?.observe(owner) { range ->
                    val least = range.minZoomRatio.toDouble()
                    val choices = productCameraZoomChoices(least, range.maxZoomRatio.toDouble(), listOfNotNull(least.takeIf { it < 0.95 }))
                    if (choices != zoomChoices) zoomChoices = choices
                }
            } catch (error: Exception) {
                Log.w("YoCamera", "Camera binding failed", error)
                failed(context.getString(R.string.camera_open_failed))
            }
        },ContextCompat.getMainExecutor(context))
    }
    /** A phone may take the large code frames on and then show nothing: the stream setup fails, or the camera is open
     *  and no picture comes. Then it is bound again with the small ones, as this lens is from there on (until the app
     *  ends): never a camera without its picture for the codes' sake. */
    private fun watchPicture(owner: LifecycleOwner, view: PreviewView, request: Int, bound: Camera, failed: (String) -> Unit) {
        fun small(why: String) {
            if (request != binding) return
            Log.w("YoCamera", "Small code frames: $why")
            smallCodes += front
            bind(owner, view, failed)
        }
        bound.cameraInfo.cameraState.observe(owner) {
            if (it.error?.code == CameraState.ERROR_STREAM_CONFIG) main.post { small("stream setup") }
        }
        var dark = 0
        main.postDelayed(object : Runnable {
            override fun run() {
                if (request != binding || view.previewStreamState.value == PreviewView.StreamState.STREAMING) return
                // In the background, or still opening (in use elsewhere): no sign of anything.
                val state = bound.cameraInfo.cameraState.value
                val open = state?.type == CameraState.Type.OPEN && state.error == null &&
                    owner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
                dark = if (open) dark + 1 else 0
                if (dark >= 3) small("no picture") else main.postDelayed(this, 1_000)
            }
        }, 1_000)
    }
    /** Frames of [size] or the next the phone has, at most four a second, read off the main thread; the analyzer drops
     *  each at once while filming. */
    private fun codeAnalysis(info: CameraInfo, size: android.util.Size): ImageAnalysis {
        codeReader?.shutdown()
        val reader = java.util.concurrent.Executors.newSingleThreadExecutor().also { codeReader = it }
        val analysis = ImageAnalysis.Builder().setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setResolutionSelector(ResolutionSelector.Builder().setResolutionStrategy(ResolutionStrategy(size,
                if (size == LargeCodes) ResolutionStrategy.FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER
                else ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER))
                .apply { if (size == LargeCodes) setResolutionFilter { sizes, _ -> smoothSizes(info, sizes) } }.build())
            .build()
        var next = 0L
        analysis.setAnalyzer(reader) { image ->
            try {
                val now = android.os.SystemClock.elapsedRealtime()
                if (filming || now < next) return@setAnalyzer
                // A slow phone reads less often: an eighth of one core at most.
                val raw = try { readQr(image).text.trim() }
                finally { next = now + maxOf(250L, 8 * (android.os.SystemClock.elapsedRealtime() - now)) }
                val code = if (parseLinkOffer(raw) != null) raw else inviteOf(raw.toUri()) ?: return@setAnalyzer
                main.post { if (!filming) codes?.invoke(listOf(code)) }
            } catch (_: com.google.zxing.NotFoundException) { /* No code in this frame. */ }
            catch (_: Exception) { /* A malformed code never stops the camera. */ }
            finally { image.close() }
        }
        return analysis
    }
    /** Large frames only where the camera gives them at 30 a second (one that says nothing about it counts as slow):
     *  its slowest stream sets the pace of the preview and the video too. */
    @androidx.annotation.OptIn(androidx.camera.camera2.interop.ExperimentalCamera2Interop::class)
    private fun smoothSizes(info: CameraInfo, sizes: List<android.util.Size>): List<android.util.Size> {
        val map = runCatching { androidx.camera.camera2.interop.Camera2CameraInfo.from(info)
            .getCameraCharacteristic(android.hardware.camera2.CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) }.getOrNull()
        return sizes.filter { size ->
            size.width * size.height <= SmallCodes.width * SmallCodes.height ||
                (runCatching { map?.getOutputMinFrameDuration(android.graphics.ImageFormat.YUV_420_888, size) }.getOrNull() ?: 0L) in 1L..33_400_000L
        }.ifEmpty { sizes }
    }
    /** The zoom a filming hold started at; the finger drawn out of the bar zooms from there, lifted it goes back. */
    private var heldZoomStart: Float? = null
    private var heldZoomTicked = false
    /** Filming, the finger at [y] drawn out of its bar ([barTop] to [barBottom], down or up, on a screen [height]
     *  high, all dp) zooms in as far as `productRecordZoom` says, back on the bar out again; true once per hold, as
     *  it starts (for the tick). */
    fun recordZoom(y: Float, barTop: Float, barBottom: Float, height: Float): Boolean {
        val active = camera ?: return false
        val start = heldZoomStart ?: zoom.also { heldZoomStart = it }
        val most = active.cameraInfo.zoomState.value?.maxZoomRatio ?: 1f
        val next = productRecordZoom(y.toDouble(), barTop.toDouble(), barBottom.toDouble(), height.toDouble(),
            start.toDouble(), most.toDouble()).toFloat()
        if (kotlin.math.abs(next - zoom) > 0.001f) {
            zoom = next
            active.cameraControl.setZoomRatio(next)
        }
        val began = !heldZoomTicked && next > start + 0.01f
        if (began) heldZoomTicked = true
        return began
    }
    fun recordZoomEnd() {
        heldZoomStart?.let { start ->
            if (zoom != start) { zoom = start; camera?.cameraControl?.setZoomRatio(start) }
        }
        heldZoomStart = null
        heldZoomTicked = false
    }
    fun flip() { front=!front }
    fun zoom() {
        zoom = productCameraZoomNext(zoomChoices, zoom.toDouble()).toFloat()
        camera?.cameraControl?.setZoomRatio(zoom)
    }
    suspend fun photo(): Uri = withContext(Dispatchers.Main) {
        suspendCancellableCoroutine { done ->
            val file=File(context.cacheDir,"capture-${UUID.randomUUID()}.jpg")
            val capture=image
            if(capture==null) { done.resumeWithException(IllegalStateException(context.getString(R.string.camera_not_ready))); return@suspendCancellableCoroutine }
            capture.targetRotation = physicalRotation ?: previewView?.display?.rotation ?: capture.targetRotation
            val metadata = ImageCapture.Metadata().apply { isReversedHorizontal = front }
            capture.takePicture(ImageCapture.OutputFileOptions.Builder(file).setMetadata(metadata).build(),ContextCompat.getMainExecutor(context),object: ImageCapture.OnImageSavedCallback {
                override fun onImageSaved(result: ImageCapture.OutputFileResults) { if(done.isActive) done.resume(Uri.fromFile(file)) else file.delete() }
                override fun onError(exception: ImageCaptureException) { file.delete(); if(done.isActive) done.resumeWithException(exception) }
            })
        }
    }
    private val main = Handler(Looper.getMainLooper())
    private var waiting: Pair<Runnable, (Uri?, VideoEnd) -> Unit>? = null
    /** [done] with the file, or null and why: [VideoEnd.EMPTY] (nothing captured) or [VideoEnd.FAILED]. */
    fun startVideo(done: (Uri?, VideoEnd) -> Unit) {
        if(recording!=null || waiting!=null) return
        val capture=video
        if(capture==null) {
            // Held right after the camera opened: the recorder is still being bound (over a second on a first open).
            // Wait for it while the finger stays, instead of "Couldn't record video" at once.
            val until=android.os.SystemClock.uptimeMillis()+3000
            val retry=object : Runnable {
                override fun run() {
                    when {
                        video!=null -> { waiting=null; startVideo(done) }
                        android.os.SystemClock.uptimeMillis()<until -> main.postDelayed(this,50)
                        else -> { waiting=null; done(null, VideoEnd.FAILED) }
                    }
                }
            }
            waiting=retry to done
            main.post(retry)
            return
        }
        capture.targetRotation = physicalRotation ?: previewView?.display?.rotation ?: capture.targetRotation
        val file=File(context.cacheDir,"capture-${UUID.randomUUID()}.mp4")
        val options=FileOutputOptions.Builder(file).setDurationLimitMillis(VideoLimitMs).build()
        var pending=capture.output.prepareRecording(context,options)
        if(ContextCompat.checkSelfPermission(context,Manifest.permission.RECORD_AUDIO)==PackageManager.PERMISSION_GRANTED) pending=pending.withAudioEnabled()
        var finished=false
        fun finish(end: VideoEnd) {
            if(finished) return
            finished=true
            stopWatch?.let(main::removeCallbacks)
            stopWatch=null
            finishStuck=null
            recording=null
            filming=false
            done(if(end==VideoEnd.FILE) Uri.fromFile(file) else null, end)
            if(end!=VideoEnd.FILE) file.delete()
        }
        // A recorder whose encoder never delivers a frame stays in "stopping" and never finalizes: the bar said
        // "Recording" for good and the camera could not be closed. Past this wait it counts as a failed recording.
        stopWatch=null
        recording=pending.start(ContextCompat.getMainExecutor(context)) { event ->
            if(event is VideoRecordEvent.Finalize) {
                finish(VideoEnd.of(event.hasError(), event.error))
            }
        }
        val started=recording
        finishStuck={ started?.close(); finish(VideoEnd.FAILED) }
        filming=true
    }
    private var stopWatch: Runnable?=null
    private var finishStuck: (() -> Unit)?=null
    fun stopVideo() {
        cancelWaiting()
        val active=recording ?: return
        active.stop()
        if(stopWatch==null) stopWatch=Runnable { stopWatch=null; finishStuck?.invoke() }.also { main.postDelayed(it, StopTimeoutMs) }
    }
    /** Let go (or closed) before the recorder was bound: nothing captured, no failure. */
    private fun cancelWaiting() {
        waiting?.let { (retry, done) -> waiting=null; main.removeCallbacks(retry); done(null, VideoEnd.EMPTY) }
    }
    fun close() {
        binding++
        cancelWaiting()
        recording?.close()
        provider?.unbindAll()
        codeReader?.shutdown()
        codeReader = null
        filming = false
        orientation.disable()
        physicalRotation = null
        previewView = null
        camera = null
        image = null
        video = null
    }
}
/** The frames codes are read in: at 640 × 480 a friend's code on their phone reads only from a hand's width away. */
private val LargeCodes = android.util.Size(1280, 960)
private val SmallCodes = android.util.Size(640, 480)
/** The lenses (true: the front one) that showed no picture with the large frames. */
private val smallCodes = mutableSetOf<Boolean>()
/** Media limits and encoding, the core's (`yo_ui`). A longer shared video is refused: Android has no trimmer. */
internal val VideoLimitMs = uniffi.yo.productVideoLimitMs().toLong()
/** How long a stopped recording may take to finalize before it counts as failed (a stuck encoder). */
private const val StopTimeoutMs = 5_000L
internal val LargestVideo = uniffi.yo.productVideoLimitBytes().toLong()
private val PhotoLongSide = uniffi.yo.productPhotoLongSide().toDouble()
private val Encoding = uniffi.yo.productEncoding()

/** A photo goes without transparency (the HEIC and JPEG it is sent as carry none): see-through pixels are laid on
 *  white, as iOS sends them, never left to the encoder, which made them black. Row by row, in place. */
internal fun flattenOnWhite(bitmap: Bitmap) {
    if (!bitmap.hasAlpha()) return
    val row = IntArray(bitmap.width)
    for (y in 0 until bitmap.height) {
        bitmap.getPixels(row, 0, bitmap.width, 0, y, bitmap.width, 1)
        for (x in row.indices) row[x] = onWhite(row[x])
        bitmap.setPixels(row, 0, bitmap.width, 0, y, bitmap.width, 1)
    }
    bitmap.setHasAlpha(false)
}

/** One unpremultiplied ARGB pixel over white, opaque. */
internal fun onWhite(argb: Int): Int {
    val a = argb ushr 24
    if (a == 255) return argb
    fun over(c: Int) = (c * a + 255 * (255 - a) + 127) / 255
    return (0xFF shl 24) or (over(argb shr 16 and 0xFF) shl 16) or (over(argb shr 8 and 0xFF) shl 8) or over(argb and 0xFF)
}

/** [work] with a handler whose thread ends after it. HeifWriter (1.2.0) starts one of its own otherwise and never ends it:
 *  one more left behind with every photo. Posted, not at once: its `close` posts the release of its codec there, which a
 *  thread already ending would refuse. */
internal inline fun <T> onOwnHandler(name: String, work: (Handler) -> T): T {
    val thread = HandlerThread(name).apply { start() }
    val handler = Handler(thread.looper)
    try { return work(handler) } finally { handler.post { thread.quitSafely() } }
}

data class PreparedMedia(val bytes: ByteArray,val width: Int,val height: Int,val video: Boolean=false,val duration: Int=0, val heic: Boolean=false)
object MediaFiles {
    suspend fun photo(context: Context,uri: Uri): PreparedMedia = withContext(Dispatchers.IO) {
        val source=ImageDecoder.createSource(context.contentResolver,uri)
        val bitmap=ImageDecoder.decodeBitmap(source) { decoder,info,_ ->
            val ratio=minOf(1.0,PhotoLongSide/maxOf(info.size.width,info.size.height))
            val width=(info.size.width*ratio).toInt().coerceAtLeast(1);val height=(info.size.height*ratio).toInt().coerceAtLeast(1)
            decoder.setTargetSize(width,height)
            // Both sides even, a row less at most, as the iPhone sends: Android 16 opens no HEIC with an odd one.
            decoder.crop=Rect(0,0,evenSide(width),evenSide(height))
            decoder.allocator=ImageDecoder.ALLOCATOR_SOFTWARE
            decoder.isMutableRequired=true
        }.also(::flattenOnWhite)
        val file = File(context.cacheDir, "prepared-${UUID.randomUUID()}.heic")
        try {
            val heic = try {
                onOwnHandler("yo-heic") { handler ->
                    HeifWriter.Builder(file.path, bitmap.width, bitmap.height, HeifWriter.INPUT_MODE_BITMAP).setHandler(handler)
                        .setQuality((Encoding.photoQuality * 100).roundToInt()).build().use { writer ->
                            writer.start()
                            writer.addBitmap(bitmap)
                            writer.stop(5_000)
                        }
                }
                file.takeIf { it.length() > 0 }?.readBytes()
            } catch (e: Exception) {
                Log.d("YoMedia", "HEIC encoder unavailable", e)
                null
            }
            val bytes = heic ?: ByteArrayOutputStream().also {
                check(bitmap.compress(Bitmap.CompressFormat.JPEG, (Encoding.photoQuality * 100).roundToInt(), it))
            }.toByteArray()
            PreparedMedia(bytes, bitmap.width, bitmap.height, heic = heic != null)
        } finally {
            file.delete()
            bitmap.recycle()
        }
    }
    /** One this phone cannot open says so, one too long so; never the system's words. */
    internal suspend fun facts(context: Context, uri: Uri, fromCamera: Boolean) = withContext(Dispatchers.IO) {
        val retriever = MediaMetadataRetriever()
        try { videoFacts(VideoLimitMs + if (fromCamera) 500L else 0L, { retriever.setDataSource(context, uri) }, retriever::extractMetadata) }
        finally { retriever.release() }
    }
    @androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
    suspend fun video(context: Context,uri: Uri,fromCamera: Boolean = false): PreparedMedia {
        val file=File(context.cacheDir,"prepared-${UUID.randomUUID()}.mp4")
        try {
            val began = android.os.SystemClock.elapsedRealtime()
            val (w, h, lengthMs, rotation) = facts(context, uri, fromCamera)
            val scale = minOf(1.0, Encoding.videoLongSide.toDouble() / maxOf(w, h), Encoding.videoShortSide.toDouble() / minOf(w, h))
            fun fit(side: Int) = ((side * scale / 2).roundToInt() * 2).coerceAtLeast(2)
            val (width, height) = if (rotation == 90 || rotation == 270) fit(h) to fit(w) else fit(w) to fit(h)
            withContext(Dispatchers.Main) {
                suspendCancellableCoroutine<Unit> { done ->
                    val item=MediaItem.Builder().setUri(uri).setClippingConfiguration(MediaItem.ClippingConfiguration.Builder().setEndPositionMs(VideoLimitMs).build()).build()
                    val stereo = ChannelMixingAudioProcessor().apply {
                        for (channels in 1..6) {
                            putChannelMixingMatrix(ChannelMixingMatrix.createForConstantPower(channels, 2))
                        }
                    }
                    val sampleRate = SonicAudioProcessor().apply { setOutputSampleRateHz(48_000) }
                    val edited = EditedMediaItem.Builder(item).setEffects(Effects(
                        listOf(stereo, sampleRate),
                        listOf(Presentation.createForWidthAndHeight(width, height, Presentation.LAYOUT_SCALE_TO_FIT)),
                    )).build()
                    val encoder = DefaultEncoderFactory.Builder(context)
                        .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(Encoding.videoBitRate.toInt()).setiFrameIntervalSeconds(2f).build())
                        .setRequestedAudioEncoderSettings(AudioEncoderSettings.Builder().setBitrate(Encoding.audioBitRate.toInt()).build())
                        .setEnableFormatFallback(false)
                        .build()
                    val builder = Transformer.Builder(context).setVideoMimeType(MimeTypes.VIDEO_H265)
                        .setAudioMimeType(MimeTypes.AUDIO_AAC)
                    if (Build.HARDWARE == "ranchu" || Build.HARDWARE == "goldfish") {
                        // The virtual hardware decoder can fail after accepting the input format.
                        val decoder = DefaultDecoderFactory.Builder(context)
                            .setMediaCodecSelector(MediaCodecSelector.PREFER_SOFTWARE).build()
                        builder.setAssetLoaderFactory(ExoPlayerAssetLoader.Factory(context, decoder, Clock.DEFAULT))
                    }
                    val transformer = builder.setPortraitEncodingEnabled(true)
                        .setUsePlatformDiagnostics(false)
                        .setEncoderFactory(encoder)
                        .addListener(object: Transformer.Listener {
                            override fun onCompleted(composition: Composition,exportResult: ExportResult) { if(done.isActive) done.resume(Unit) }
                            // Its words are the codec's ("Codec exception: CodecInfo{…}"), never the screen's.
                            override fun onError(composition: Composition,exportResult: ExportResult,exportException: ExportException) {
                                if(done.isActive) done.resumeWithException(IllegalStateException(context.getString(R.string.video_not_prepared),exportException))
                            }
                        }).build()
                    done.invokeOnCancellation { Handler(Looper.getMainLooper()).post { transformer.cancel(); file.delete() } }
                    transformer.start(edited,file.absolutePath)
                }
            }
            Log.i("YoMedia", "video made in ${android.os.SystemClock.elapsedRealtime() - began} ms")
            return withContext(Dispatchers.IO) {
                require(file.length() in 1..LargestVideo) { context.getString(R.string.video_too_large) }
                val retriever=android.media.MediaMetadataRetriever()
                try {
                    retriever.setDataSource(file.path)
                    PreparedMedia(file.readBytes(),retriever.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toInt() ?: width,
                        retriever.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toInt() ?: height,true,
                        (retriever.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION)?.toInt() ?: lengthMs.toInt()).coerceAtMost(VideoLimitMs.toInt()))
                } finally { retriever.release() }
            }
        } finally { withContext(NonCancellable + Dispatchers.IO) { file.delete() } }
    }
}
