package app.justyo.android

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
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
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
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
private val drawingNow = CoroutineScope(SupervisorJob() + drawer)
private const val DRAW_MS = 5_000L

/** Draws the widget as things stand and returns once the launcher has it. Glance's own `update` draws in a work: Android
 *  stops that one as another app opens (a Samsung, 22.12.) and runs it again up to a minute later, the widget showing
 *  and sending to what it did before. Only where this fails is it left to that work. */
internal suspend fun GlanceAppWidget.draw(context: Context, id: GlanceId) {
    val drawn = try {
        withTimeoutOrNull(DRAW_MS) {
            context.repository.state.first { !it.loading }
            // One at a time: the last one drawn is the newest, and Glance composes a widget only once at a time.
            drawing.withLock {
                withContext(drawer) {
                    val manager = AppWidgetManager.getInstance(context)
                    val widget = GlanceAppWidgetManager(context).getAppWidgetId(id)
                    manager.updateAppWidget(widget, compose(context, id, manager.getAppWidgetOptions(widget)))
                }
            }
        } != null
    } catch (e: CancellationException) {
        currentCoroutineContext().ensureActive()
        false
    } catch (e: Exception) {
        Log.w("YoWidget", "Widget not drawn at once", e)
        false
    }
    if (!drawn) update(context, id)
}

internal suspend fun GlanceAppWidget.drawAll(context: Context) =
    GlanceAppWidgetManager(context).getGlanceIds(javaClass).forEach { draw(context, it) }

/** Android's own requests (placed, resized, the phone or the app restarted) are drawn at once too. */
abstract class YoGlanceReceiver : GlanceAppWidgetReceiver() {
    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
        super.onUpdate(context, appWidgetManager, appWidgetIds)
        drawNow(context, appWidgetIds)
    }

    override fun onAppWidgetOptionsChanged(context: Context, appWidgetManager: AppWidgetManager, appWidgetId: Int, newOptions: Bundle) {
        super.onAppWidgetOptionsChanged(context, appWidgetManager, appWidgetId, newOptions)
        drawNow(context, intArrayOf(appWidgetId))
    }

    private fun drawNow(context: Context, ids: IntArray) {
        val app = context.applicationContext
        drawingNow.launch {
            val manager = GlanceAppWidgetManager(app)
            ids.forEach { id -> widgetHostCall { glanceAppWidget.draw(app, manager.getGlanceIdBy(id)) } }
        }
    }
}

/** An active tile needs a fresh snapshot even when signing in without a last sender. */
internal suspend fun updateSenderWidgets(context: Context, state: StateFlow<AppState>) {
    state.senderChanges().map {
        val sender = it.widgetSender()
        Triple(it.username != null, sender?.key, sender?.widgetName())
    }.distinctUntilChanged().collect {
        widgetHostCall { TileService.requestListeningState(context, ComponentName(context, YoBackTile::class.java)) }
        widgetHostCall { YoBackWidget().drawAll(context) }
        widgetHostCall { YoFromWidget().drawAll(context) }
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
        context.repository.state.first { !it.loading }.widgetSender() ?: return
        sent.tap(glanceId, { YoBackWidget().draw(context, glanceId) }) { say ->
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
