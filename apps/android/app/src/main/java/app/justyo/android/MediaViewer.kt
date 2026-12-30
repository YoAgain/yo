package app.justyo.android

import android.animation.ValueAnimator
import android.view.HapticFeedbackConstants
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.unit.toSize
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.IntOffset
import kotlinx.coroutines.flow.collectLatest
import uniffi.yo.productHoldZoom
import kotlin.math.roundToInt
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.Uri
import android.widget.VideoView
import androidx.activity.compose.PredictiveBackHandler
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.*
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.sp
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.content.edit
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import kotlinx.coroutines.*
import java.io.File
import java.util.UUID

/** The finger holding a bar's media sign while its photos show, on the screen in px (null once lifted). */
@Stable class HeldFinger {
    var point by mutableStateOf<Offset?>(null)
    var barBottom by mutableFloatStateOf(0f)
}

/** The finger on a bar's media sign after it went down (which opens them). */
sealed interface MediaTouch {
    data object Tapped : MediaTouch
    data object Released : MediaTouch
    data class Moved(val point: Offset, val barBottom: Float) : MediaTouch
}

/** Photos and videos, as Stories. The finger that opened them, drawn down out of its bar, zooms in around itself
 *  (`productHoldZoom`); moved, it pans; back at the bar or lifted, the picture springs back. */
@Composable fun MediaViewer(repo: Repository,queue: List<Received>,finger: HeldFinger = remember { HeldFinger() },onClose: ()->Unit) {
    val uiResources=androidx.compose.ui.platform.LocalResources.current

    val context=LocalContext.current
    val state by repo.state.collectAsStateWithLifecycle()
    val session=remember { repo.sessionId }
    var index by remember { mutableIntStateOf(0) }
    var bitmap by remember { mutableStateOf<android.graphics.Bitmap?>(null) }
    var video by remember { mutableStateOf<File?>(null) }
    var player by remember { mutableStateOf<VideoView?>(null) }
    val settings = remember { context.getSharedPreferences("viewer", android.content.Context.MODE_PRIVATE) }
    var muted by remember { mutableStateOf(settings.getBoolean("muted", false)) }
    var audioPlayer by remember { mutableStateOf<MediaPlayer?>(null) }
    LaunchedEffect(muted, audioPlayer) {
        val volume = if (muted) 0f else 1f
        audioPlayer?.setVolume(volume, volume)
    }
    val audio = remember { ViewerAudio.of(context) }
    var soundTrack by remember { mutableStateOf(false) }
    // Left with the viewer open: the video's surface goes and it stops; back again it is prepared anew.
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { audio.giveBack() }
    var held by remember { mutableStateOf(false) }
    var progress by remember { mutableFloatStateOf(0f) }
    var ready by remember { mutableStateOf(false) }
    /** The showing video has moved: only now it counts as seen and its time runs. */
    var played by remember { mutableStateOf(false) }
    var videoRatio by remember { mutableFloatStateOf(0f) }
    val currentHeld by rememberUpdatedState(held)
    val viewed=remember { mutableListOf<Received>() }
    val opened=remember { mutableMapOf<String,ByteArray>() }
    val files=remember { mutableListOf<File>() }
    /** Never again: noted at once, its file goes as the viewer closes. */
    fun seen(item: Received) {
        if(viewed.any { it.id==item.id }) return
        viewed+=item
        repo.command { if(sessionId==session) media.seen(item) }
    }
    fun finish(discard: Boolean = false) {
        player?.stopPlayback()
        audio.giveBack()
        // Swiped away: this one and the unseen rest, not one passed by before.
        if(discard) queue.getOrNull(index)?.let(::seen)
        val gone=if(discard) viewed+queue.drop(index) else viewed.toList()
        repo.command { if(sessionId==session) media.forget(gone);files.forEach { it.delete() } }
        onClose()
    }
    DisposableEffect(Unit) { onDispose { player?.stopPlayback();audio.giveBack();repo.command { if(sessionId==session) media.forget(viewed.toList());files.forEach { it.delete() } } } }
    LaunchedEffect(index) {
        audioPlayer=null;progress=0f;ready=false;played=false;bitmap=null;video=null;videoRatio=0f;soundTrack=false;player?.stopPlayback()
        if(index>=queue.size) { finish();return@LaunchedEffect }
        val item=queue[index]
        try {
            val bytes=withContext(Dispatchers.IO) { opened[item.id] ?: repo.media.open(item).also { opened[item.id]=it } }
            if(item.video) {
                video=withContext(Dispatchers.IO) { File(context.cacheDir,"view-${UUID.randomUUID()}.mp4").also { it.writeBytes(bytes);files+=it } }
            } else {
                val photo=withContext(Dispatchers.IO) { decodePhoto(bytes, 2048.0) }
                if(viewed.none { it.id==item.id }) { withContext(Dispatchers.IO) { repo.media.seen(item) };viewed+=item }
                bitmap=photo
                audio.shows(video = false, soundTrack = false, muted = muted)
                ready=true
            }
        } catch(e: CancellationException) { throw e }
        catch(e: Exception) {
            // It never opens (a damaged copy, gone from the hub): said, then forgotten like a seen one, and the
            // next one shows. Kept, it came first in this queue again and again and held back every newer one.
            android.util.Log.w("YoMedia", "open failed", e)
            repo.command { error(uiResources.getString(R.string.ui_couldn_t_open_this_photo_or_video)) }
            if(viewed.none { it.id==item.id }) viewed+=item
            index++
        }
    }
    // By the file or picture itself, a new one each time: a mere yes or no could be the same again before anyone looked.
    val showing: Any? = video ?: bitmap
    LaunchedEffect(index,held,showing) {
        val current = index
        val item = queue.getOrNull(current) ?: return@LaunchedEffect
        if((video ?: bitmap)==null) return@LaunchedEffect
        if(held) { player?.pause();return@LaunchedEffect }
        if(item.video) {
            player?.start()
            // Not seen: it stays on its bar for another try, and those after it still show.
            if(!moves { player?.currentPosition ?: 0 }) { if(index==current) index++;return@LaunchedEffect }
            played=true
            seen(item)
        }
        val duration=if(item.video) item.duration.coerceIn(1,VideoLimitMs.toInt()) else 3000
        var last=android.os.SystemClock.elapsedRealtime()
        while(progress<1f) { delay(16);val now=android.os.SystemClock.elapsedRealtime();progress+=((now-last)/duration.toFloat());last=now }
        if (index == current) index++
    }
    // The held finger's zoom: followed as it moves, sprung back once lifted or at the bar; a light tick as it starts.
    // Animations off (Remove animations): no spring, the picture still zooms.
    val hostView = LocalView.current
    val density = LocalDensity.current.density
    var screen by remember { mutableStateOf(Rect.Zero) }
    val zoomScale = remember { Animatable(1f) }
    val zoomX = remember { Animatable(0f) }
    val zoomY = remember { Animatable(0f) }
    LaunchedEffect(finger) {
        snapshotFlow { finger.point }.collectLatest { point ->
            val zoom = point?.takeIf { screen.width > 0f }?.let {
                productHoldZoom(((it.x - screen.left) / density).toDouble(), ((it.y - screen.top) / density).toDouble(),
                    ((finger.barBottom - screen.top) / density).toDouble(), (screen.width / density).toDouble(),
                    (screen.height / density).toDouble())
            }
            val scale = zoom?.scale?.toFloat() ?: 1f
            val x = (zoom?.x?.toFloat() ?: 0f) * density
            val y = (zoom?.y?.toFloat() ?: 0f) * density
            if (zoomScale.value == 1f && scale > 1f) hostView.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
            if (scale == 1f && zoomScale.value != 1f && ValueAnimator.areAnimatorsEnabled()) coroutineScope {
                val back = spring<Float>(dampingRatio = 0.6f, stiffness = Spring.StiffnessMediumLow)
                launch { zoomX.animateTo(0f, back) }
                launch { zoomY.animateTo(0f, back) }
                zoomScale.animateTo(1f, back)
            } else {
                zoomScale.snapTo(scale)
                zoomX.snapTo(x)
                zoomY.snapTo(y)
            }
        }
    }
    Dialog(onDismissRequest = { finish() }, properties = DialogProperties(
        usePlatformDefaultWidth = false, decorFitsSystemWindows = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        val decor = LocalView.current
        DisposableEffect(decor) {
            val window = (decor.parent as? DialogWindowProvider)?.window
            window?.let {
                WindowCompat.getInsetsController(it, decor).apply {
                    systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                    hide(WindowInsetsCompat.Type.systemBars())
                }
            }
            onDispose { }
        }
        PredictiveBackHandler { events -> events.collect { }; finish() }
        BoxWithConstraints(Modifier.fillMaxSize().clipToBounds().background(Color.Black)
            .onGloballyPositioned { screen = Rect(it.positionOnScreen(), it.size.toSize()) }
            .pointerInput(index) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false)
                held = true
                val up = try { waitForUpOrCancellation() } finally { held = false }
                if (up != null) {
                    val delta = up.position - down.position
                    if (delta.y > 90 && delta.y > kotlin.math.abs(delta.x)) finish(true)
                    else if (up.uptimeMillis - down.uptimeMillis < 300) {
                        // Tapped on or back: gone as if viewed, a video that has not moved too.
                        if (ready || video != null) queue.getOrNull(index)?.let(::seen)
                        index = if (down.position.x < size.width / 3) (index - 1).coerceAtLeast(0) else index + 1
                    }
                }
            }
        }, contentAlignment = Alignment.Center) {
            bitmap?.let {
                Image(it.asImageBitmap(), uiResources.getString(R.string.ui_photo), Modifier.fillMaxSize().graphicsLayer {
                    scaleX = zoomScale.value
                    scaleY = zoomScale.value
                    translationX = zoomX.value
                    translationY = zoomY.value
                }, contentScale = ContentScale.Crop)
            }
            video?.let { file -> key(file.path) {
                val width = if (videoRatio > 0f) maxOf(maxWidth, maxHeight * videoRatio) else maxWidth
                val height = if (videoRatio > 0f) width / videoRatio else maxHeight
                val current = index
                AndroidView(factory = { ctx -> VideoView(ctx).apply {
                    setSecure(true)
                    player = this
                    setAudioFocusRequest(AudioManager.AUDIOFOCUS_NONE) // `audio` asks, only for a video heard
                    setVideoURI(Uri.fromFile(file))
                    setOnPreparedListener {
                        val volume = if (muted) 0f else 1f
                        it.setVolume(volume, volume)
                        audioPlayer = it
                        soundTrack = runCatching {
                            it.trackInfo.any { track -> track.trackType == MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_AUDIO }
                        }.getOrDefault(true)
                        audio.shows(video = true, soundTrack = soundTrack, muted = muted)
                        if (it.videoWidth > 0 && it.videoHeight > 0) videoRatio = it.videoWidth.toFloat() / it.videoHeight
                        ready = true
                        if (!currentHeld) start()
                    }
                    setOnErrorListener { _, _, _ ->
                        repo.command { error(uiResources.getString(R.string.ui_couldn_t_open_this_photo_or_video)) }
                        if (played && index == current) index++  // else it is passed by unseen, with time to swipe it away
                        true
                    }
                    setOnCompletionListener { if (index == current) { queue.getOrNull(current)?.let(::seen); index++ } }
                } }, modifier = Modifier  // a SurfaceView: its surface ignores a layer's scale, so laid out bigger instead
                    .offset { IntOffset(zoomX.value.roundToInt(), zoomY.value.roundToInt()) }
                    .requiredSize(width * zoomScale.value, height * zoomScale.value))
            } }
            // Never a still of it: one not seen yet would show for as long as a finger rests.
            if (video != null && !played) Box(Modifier.fillMaxSize().background(Color.Black))
            if (!ready || video != null && !played) CircularProgressIndicator(color = Color.White)
            Column(Modifier.align(Alignment.TopCenter).fillMaxWidth()
                .background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = .55f), Color.Transparent)))
                .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))
                .padding(horizontal = 8.dp, vertical = 4.dp)) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(3.dp)) {
                    queue.forEachIndexed { i, _ ->
                        LinearProgressIndicator(
                            progress = { if (i < index) 1f else if (i == index) progress else 0f },
                            modifier = Modifier.weight(1f).height(3.dp), color = Color.White,
                            trackColor = Color.White.copy(alpha = .35f), gapSize = 0.dp, drawStopIndicator = {},
                        )
                    }
                }
                Row(Modifier.fillMaxWidth().padding(start = 4.dp, top = 10.dp), verticalAlignment = Alignment.Top) {
                    val title = queue.getOrNull(index)?.let { current ->
                        val target = state.friends.firstOrNull { it.target == current.target }
                        val sender = state.friends.firstOrNull { it.user == current.sender }?.name
                            ?: state.listRows[target?.key]?.senders?.firstOrNull { it.user == current.sender }?.name
                        if (target?.group != null) {
                            uiResources.getString(R.string.media_sender_in_group,
                                sender ?: uiResources.getString(R.string.media_unknown_sender), target.name)
                        } else target?.name ?: sender ?: "Yo"
                    }.orEmpty()
                    Text(title, Modifier.weight(1f), color = Color.White, fontFamily = YoFont, fontSize = 17.sp,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (queue.getOrNull(index)?.video == true) IconButton(onClick = {
                        muted = !muted
                        settings.edit { putBoolean("muted", muted) }
                        audio.shows(video = true, soundTrack = soundTrack, muted = muted)
                    }) {
                        Icon(if (muted) Icons.AutoMirrored.Filled.VolumeOff else Icons.AutoMirrored.Filled.VolumeUp,
                            stringResource(if (muted) R.string.unmute_video else R.string.mute_video), tint = Color.White)
                    }
                    IconButton(onClick = { finish() }) {
                        Icon(Icons.Default.Close, uiResources.getString(R.string.ui_close), tint = Color.White)
                    }
                }
            }
        }
    }
}
