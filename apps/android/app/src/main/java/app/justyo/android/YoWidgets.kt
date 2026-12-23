package app.justyo.android

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.core.content.edit
import androidx.core.net.toUri
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalSize
import androidx.glance.action.Action
import androidx.glance.action.ActionParameters
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetManager
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.ActionCallback
import androidx.glance.appwidget.action.actionRunCallback
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.compose
import androidx.glance.appwidget.provideContent
import androidx.glance.layout.Alignment
import androidx.glance.layout.Column
import androidx.glance.layout.size
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.Operation
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.await
import androidx.work.workDataOf
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit
import uniffi.yo.ListKind
import uniffi.yo.ProductText
import uniffi.yo.productDisplayTiming
import uniffi.yo.productNotificationLine

/** Scrolling changes list presentation, but the same contacts and receipts still identify the sender. */
private fun StateFlow<AppState>.senderChanges() = filter { !it.loading }.distinctUntilChanged { old, new ->
    old.username == new.username && old.friends === new.friends && old.lastReceived === new.lastReceived
}

private val drawing = Mutex()
private val drawer = Dispatchers.Default.limitedParallelism(1)
private val drawingNow = CoroutineScope(SupervisorJob() + Dispatchers.Default)
internal const val DRAW_MS = 5_000L
/** Less than the 10 s Android gives a broadcast. */
private const val BROADCAST_MS = 8_000L

/** Draws the widget as things stand and returns once the launcher has it. Glance's own `update` draws in a work: Android
 *  stops that one as another app opens (a Samsung, 22.12.) and runs it again up to a minute later, the widget showing
 *  and sending to what it did before; and it could lay an older picture over a newer one. So no session of Glance's is
 *  ever started: what fails here is left to [WidgetDraw], which draws as things stand then, in line with all others. */
internal suspend fun GlanceAppWidget.draw(context: Context, id: GlanceId, ms: Long = DRAW_MS) {
    val widget = GlanceAppWidgetManager(context).getAppWidgetId(id)
    if (!drawnWithin(ms) { drawOnce(context, id, widget) }) WidgetDraw.enqueue(context, widget).await()
}

private suspend fun GlanceAppWidget.drawOnce(context: Context, id: GlanceId, widget: Int) {
    context.repository.state.first { !it.loading }
    // One at a time: the last one drawn is the newest, and Glance composes a widget only once at a time.
    drawing.withLock {
        withContext(drawer) {
            val manager = AppWidgetManager.getInstance(context)
            // Removed meanwhile: nothing to draw.
            if (manager.getAppWidgetInfo(widget) != null) {
                manager.updateAppWidget(widget, compose(context, id, manager.getAppWidgetOptions(widget)))
            }
        }
    }
}

/** Whether [draw] came to its end within [ms]. */
internal suspend fun drawnWithin(ms: Long, draw: suspend () -> Unit): Boolean = try {
    withTimeoutOrNull(ms) { draw(); true } == true
} catch (_: CancellationException) {
    // The composition's own end, unless we are cancelled ourselves.
    currentCoroutineContext().ensureActive()
    false
} catch (e: Exception) {
    Log.w("YoWidget", "Widget not drawn", e)
    false
}

/** Runs [work] and calls [finish] once: at its end, however it ends, or after [ms], [work] then going on as it can. */
internal fun CoroutineScope.holding(ms: Long, finish: () -> Unit, work: suspend () -> Unit) = launch {
    try {
        val job = drawingNow.launch { widgetHostCall { work() } }
        withTimeoutOrNull(ms) { job.join() }
    } finally {
        finish()
    }
}

/** One tap's redraws: each waits for the [tapped] widget alone, whose broadcast has little time. The [others] are drawn after
 *  it, on their own; the next redraw does not wait behind them but draws them anew itself. */
internal fun tappedFirst(tapped: suspend (ms: Long) -> Unit, others: suspend () -> Unit): suspend (Long) -> Unit {
    var rest: Job? = null
    return { ms ->
        rest?.cancel()
        tapped(ms)
        rest = drawingNow.launch { widgetHostCall { others() } }
    }
}

/** Draws all widgets of [receiver] [but] one. By Android's own list: Glance's knows only receivers its
 *  `onUpdate` ran for. */
internal suspend fun GlanceAppWidget.drawAll(context: Context, receiver: Class<out YoGlanceReceiver>, but: GlanceId? = null) {
    val manager = GlanceAppWidgetManager(context)
    for (widget in AppWidgetManager.getInstance(context).getAppWidgetIds(ComponentName(context, receiver))) {
        // Null: removed meanwhile.
        val id = runCatching { manager.getGlanceIdBy(widget) }.getOrNull()
        if (id != null && id != but) draw(context, id)
    }
}

/** Android's own requests (placed, resized, the phone or the app restarted) are drawn at once, the broadcast held until
 *  then: Android may freeze a process without one. Glance's own handling of these two starts its session ([draw]), so it
 *  is left out; what else it does is done here ([WidgetDraw.keep]) or not needed ([drawAll]). */
@SuppressLint("MissingSuperCall")
abstract class YoGlanceReceiver : GlanceAppWidgetReceiver() {
    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) =
        drawNow(context.applicationContext, appWidgetIds)

    override fun onAppWidgetOptionsChanged(context: Context, appWidgetManager: AppWidgetManager, appWidgetId: Int, newOptions: Bundle) =
        drawNow(context.applicationContext, intArrayOf(appWidgetId))
}

/** After Yo's own update: Android may stop Yo once more right then and drop its requests to the widgets with it (a Samsung,
 *  23.12., 2 of 10), and they stayed empty until Yo was opened. This one comes after. */
class WidgetsAfterUpdate : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
        val app = context.applicationContext
        drawNow(app, allWidgets { AppWidgetManager.getInstance(app).getAppWidgetIds(ComponentName(app, it)) })
    }
}

/** Every widget of Yo's; none on a device without widgets, where Android has no manager of them. */
internal fun allWidgets(of: (Class<out YoGlanceReceiver>) -> IntArray): IntArray =
    runCatching { WidgetReceivers.flatMap { of(it).asList() } }.getOrDefault(emptyList()).toIntArray()

private val WidgetReceivers = listOf(YoWidgetReceiver::class.java, YoBackWidgetReceiver::class.java,
    YoFromWidgetReceiver::class.java, YoCameraWidgetReceiver::class.java)

/** What draws [widget]; null: removed meanwhile. */
private fun faceOf(context: Context, widget: Int): GlanceAppWidget? {
    val receiver = AppWidgetManager.getInstance(context).getAppWidgetInfo(widget)?.provider?.className
    return WidgetReceivers.firstOrNull { it.name == receiver }?.getDeclaredConstructor()?.newInstance()?.glanceAppWidget
}

/** Draws [widgets], this broadcast held until then. */
private fun BroadcastReceiver.drawNow(context: Context, widgets: IntArray) {
    if (widgets.isEmpty()) return
    // As Glance: there a broadcast cannot be held, so all is handed over before it ends.
    if (Build.MANUFACTURER == "vivo" && Build.VERSION.SDK_INT < 35) {
        widgets.forEach { WidgetDraw.enqueue(context, it) }
        WidgetDraw.keep(context)
        return
    }
    // Null or "already finished" on some phones.
    val held: BroadcastReceiver.PendingResult? = goAsync()
    drawingNow.holding(BROADCAST_MS, { runCatching { held?.finish() } }) {
        coroutineScope {
            val manager = GlanceAppWidgetManager(context)
            widgets.forEach { launch { widgetHostCall { faceOf(context, it)?.draw(context, manager.getGlanceIdBy(it)) } } }
        }
        WidgetDraw.keep(context).await()
    }
}

/** Draws a widget that could not be drawn at once. */
class WidgetDraw(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result {
        val widget = inputData.getInt("widget", AppWidgetManager.INVALID_APPWIDGET_ID)
        val face = faceOf(applicationContext, widget) ?: return Result.success()
        val id = runCatching { GlanceAppWidgetManager(applicationContext).getGlanceIdBy(widget) }.getOrNull() ?: return Result.success()
        return when {
            drawnWithin(60_000) { face.drawOnce(applicationContext, id, widget) } -> Result.success()
            runAttemptCount < 4 -> Result.retry()
            else -> Result.failure()
        }
    }

    companion object {
        fun enqueue(context: Context, widget: Int): Operation =
            WorkManager.getInstance(context).enqueueUniqueWork("yo-widget-$widget", ExistingWorkPolicy.REPLACE,
                OneTimeWorkRequestBuilder<WidgetDraw>().setInputData(workDataOf("widget" to widget)).build())

        /** As Glance's own (b/119920965): with no work left WorkManager switches a part of the app off, with the next one on
         *  again, and Android asks for every widget anew each time. This one never comes up. */
        fun keep(context: Context): Operation =
            WorkManager.getInstance(context).enqueueUniqueWork("yo-widget-keep", ExistingWorkPolicy.KEEP,
                OneTimeWorkRequestBuilder<WidgetDraw>().setInitialDelay(3650, TimeUnit.DAYS)
                    .setConstraints(Constraints.Builder().setRequiresCharging(true).build()).build())
    }
}

/** An active tile needs a fresh snapshot even when signing in without a last sender. */
internal suspend fun updateSenderWidgets(context: Context, state: StateFlow<AppState>) {
    state.senderChanges().map {
        val sender = it.widgetSender()
        Triple(it.username != null, sender?.key, sender?.widgetName())
    }.distinctUntilChanged().collect {
        widgetHostCall { TileService.requestListeningState(context, ComponentName(context, YoBackTile::class.java)) }
        widgetHostCall { YoBackWidget().drawAll(context, YoBackWidgetReceiver::class.java) }
        widgetHostCall { YoFromWidget().drawAll(context, YoFromWidgetReceiver::class.java) }
    }
}

/** A launcher or System UI failure must not end the repository's updates. */
private inline fun widgetHostCall(block: () -> Unit) {
    try {
        block()
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w("YoWidget", "Widget host update failed", e)
    }
}

private suspend fun GlanceAppWidget.provideSender(context: Context, content: @Composable (String?) -> Unit) {
    val state = context.repository.state
    val initial = state.first { !it.loading }.widgetSender()?.widgetName()
    provideContent {
        val name by remember { state.senderChanges().map { it.widgetSender()?.widgetName() }.distinctUntilChanged() }.collectAsState(initial)
        content(name)
    }
}

@Composable
private fun WidgetFace(action: Action?, content: @Composable () -> Unit) {
    val base = widgetBackground()
    Column(if (action == null) base else base.clickable(action),
        horizontalAlignment = Alignment.CenterHorizontally, verticalAlignment = Alignment.CenterVertically) {
        content()
    }
}

class YoBackWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Exact
    override val previewSizeMode = SizeMode.Single

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        provideSender(context) { name ->
            val sent by WidgetBack.sent.collectAsState()
            BackFace(context, name, sent[id]?.words, if (name == null) null else actionRunCallback<WidgetBack>())
        }
    }

    override suspend fun providePreview(context: Context, widgetCategory: Int) {
        provideContent { BackFace(context, context.resources.getStringArray(R.array.widget_sample_names).first(), null, null) }
    }
}

@Composable
private fun BackFace(context: Context, name: String?, sent: String?, action: Action?) {
    val size = LocalSize.current
    val captionHeight = if (name != null && sent == null) minOf(19.dp, size.height / 3) else 0.dp
    val title = when {
        sent != null -> sent
        name == null -> copy(ProductText.NO_YO_BACK)
        else -> name
    }
    WidgetFace(action) {
        val height = minOf(40.dp, size.height - captionHeight)
        WidgetWords(context, title, minOf(28f, height.value * 0.8f), size.width, height)
        if (captionHeight > 0.dp) WidgetWords(context, copy(ProductText.YO_BACK), 13f, size.width, captionHeight)
    }
}

/** Each widget keeps its own feedback until the most recent tap's timer expires. */
class WidgetBack : ActionCallback {
    override suspend fun onAction(context: Context, glanceId: GlanceId, parameters: ActionParameters) {
        // Not known in time: the work finds out.
        val state = withTimeoutOrNull(KNOWN_MS) { context.repository.state.first { !it.loading } }
        if (state != null && state.widgetSender() == null) return
        sent.tap(glanceId, { YoBackWidget().draw(context, glanceId, it) }) { say ->
            WidgetSent.follow(context.repository.widgetEnds, { YoWork.enqueue(context, "send", latest = true) }, say)
        }
    }

    companion object {
        internal val sent = MutableStateFlow(emptyMap<GlanceId, WidgetSaid>())
    }
}

class YoFromWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Exact
    override val previewSizeMode = SizeMode.Single

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        provideSender(context) { name -> FromFace(context, name, actionStartActivity(Intent(context, MainActivity::class.java))) }
    }

    override suspend fun providePreview(context: Context, widgetCategory: Int) {
        provideContent { FromFace(context, context.resources.getStringArray(R.array.widget_sample_names).first(), null) }
    }
}

@Composable
private fun FromFace(context: Context, name: String?, action: Action?) {
    val size = LocalSize.current
    val line = remember(name) { name?.let { productNotificationLine(it, ListKind.YO, false, Words) } ?: copy(ProductText.YO) }
    WidgetFace(action) { WidgetWords(context, line, 24f, size.width, minOf(size.height, 40.dp)) }
}

private fun cameraIntent(context: Context) = Intent(Intent.ACTION_VIEW, "yo://camera".toUri()).setPackage(context.packageName)

class YoCameraWidget : GlanceAppWidget() {
    override val sizeMode = SizeMode.Exact
    override val previewSizeMode = SizeMode.Responsive(setOf(DpSize(48.dp, 48.dp), DpSize(64.dp, 64.dp)))

    override suspend fun provideGlance(context: Context, id: GlanceId) {
        context.repository.state.first { !it.loading }
        provideContent { CameraFace(context, actionStartActivity(cameraIntent(context))) }
    }

    override suspend fun providePreview(context: Context, widgetCategory: Int) {
        provideContent { CameraFace(context, null) }
    }
}

@Composable
private fun CameraFace(context: Context, action: Action?) {
    val size = LocalSize.current
    val caption = context.getString(R.string.ui_camera)
    val showCaption = size.width >= 64.dp && size.height >= 64.dp
    WidgetFace(action) {
        Image(ImageProvider(R.drawable.ic_widget_camera), if (showCaption) null else caption, GlanceModifier.size(32.dp))
        if (showCaption) WidgetWords(context, caption, 13f, size.width, 20.dp)
    }
}

class YoBackWidgetReceiver : YoGlanceReceiver() {
    override val glanceAppWidget = YoBackWidget()
}

class YoFromWidgetReceiver : YoGlanceReceiver() {
    override val glanceAppWidget = YoFromWidget()
}

class YoCameraWidgetReceiver : YoGlanceReceiver() {
    override val glanceAppWidget = YoCameraWidget()
}

/** Remember each success so a rate-limited receiver gets the next launch's quota. */
@RequiresApi(35)
internal suspend fun publishWidgetPreviews(context: Context) {
    val preferences = context.getSharedPreferences("widget-previews", Context.MODE_PRIVATE)
    val manager = GlanceAppWidgetManager(context)
    for (receiver in listOf(YoWidgetReceiver::class, YoBackWidgetReceiver::class, YoFromWidgetReceiver::class, YoCameraWidgetReceiver::class)) {
        val key = receiver.java.name
        if (preferences.getString(key, null) == BuildConfig.YO_BUILD) continue
        widgetHostCall {
            if (manager.setWidgetPreviews(receiver) == GlanceAppWidgetManager.SET_WIDGET_PREVIEWS_RESULT_SUCCESS) {
                preferences.edit { putString(key, BuildConfig.YO_BUILD) }
            }
        }
    }
}

class YoCameraTile : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            state = Tile.STATE_INACTIVE
            updateTile()
        }
    }

    override fun onClick() {
        if (isLocked) unlockAndRun { openCamera() } else openCamera()
    }

    // Android 13 has only the Intent form.
    @android.annotation.SuppressLint("StartActivityAndCollapseDeprecated")
    private fun openCamera() {
        val intent = cameraIntent(this).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 0, intent, PendingIntent.FLAG_IMMUTABLE))
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}
