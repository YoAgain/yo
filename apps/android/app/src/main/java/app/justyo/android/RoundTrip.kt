package app.justyo.android

import android.view.HapticFeedbackConstants
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.offset
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.yo.YoException

/** The Yo to Yo round trip with PING, one for the titles and Status (iOS `RoundTripProbe`): at most one measurement at
 *  a time, never kept. Every tap shows at once and ends in an answer: a tap during a measurement takes that one's
 *  result, one right after a result shows it again. Only on [scope]'s one thread (the app's main one). */
internal class RoundTrip(
    private val scope: CoroutineScope,
    /** Between a result and the next measurement: about four signed requests each, of the 1200 a minute the hub takes
     *  from a device for everything (its Yos too). Tapped without a pause, they would use them up. */
    private val gap: Long = 1_000,
    /** The core gives up after 10 s, but may wait for its turn first: said by then, whatever it still does. */
    private val deadline: Long = 12_000,
    private val shownFor: Long = 2_000,
) {
    /** Beside the title. */
    sealed interface Note {
        /** Measuring; the number that stood there until then stays, dimmed. */
        data class Waiting(val last: ULong?) : Note
        /** null: no answer. */
        data class Result(val milliseconds: ULong?) : Note
    }

    var running by mutableStateOf(false)
        private set
    var measured by mutableStateOf(false)
        private set
    var milliseconds by mutableStateOf<ULong?>(null)
        private set
    var note by mutableStateOf<Note?>(null)
        private set
    /** How many measurements of a tap ended (the haptic). */
    var told by mutableIntStateOf(0)
        private set

    /** Whose result this is (`Session.id`; null: nobody's): another session starts anew. */
    private var session: Long? = null
    private var run = 0
    private var tapped = false
    private var overdue = false
    private var fresh = false
    private var hiding: Job? = null

    /** For [session] (null: signed out). [quiet]: the Status row's, nothing beside the title. */
    fun start(session: Long?, quiet: Boolean = false, measure: suspend () -> ULong?) {
        if (session == null) {
            forget()
            measured = true
            if (!quiet) show(null)
            return
        }
        if (session != this.session) { forget(); this.session = session }
        when {
            quiet -> if (!running) begin(measure)
            overdue || (fresh && !running) -> show(milliseconds)
            else -> { tapped = true; waiting(); if (!running) begin(measure) }
        }
    }

    /** What was measured is [session]'s (null: signed out). */
    fun isOf(session: Long?) = session == this.session

    /** The session [ended] (from any thread): nothing of it shows or is told any more, whatever still runs. The next
     *  one's, begun by the time this has its turn, stays. */
    fun signedOut(ended: Long) { scope.launch { if (session == ended) forget() } }

    private fun forget() {
        run++ // what still runs is another account's: its answer counts for nothing
        running = false; measured = false; milliseconds = null
        tapped = false; overdue = false; fresh = false; session = null
        hiding?.cancel(); note = null
    }

    private fun begin(measure: suspend () -> ULong?) {
        val mine = ++run
        running = true
        scope.launch {
            val result = measure()
            if (run != mine) return@launch
            val late = overdue
            running = false; overdue = false; fresh = true
            if (!late || result != null) end(result)
            delay(gap)
            if (run == mine) fresh = false
        }
        scope.launch {
            delay(deadline)
            if (run != mine || !running) return@launch
            overdue = true
            end(null)
        }
    }

    private fun end(result: ULong?) {
        milliseconds = result
        measured = true
        if (!tapped) return
        tapped = false
        show(result)
        told++
    }

    private fun waiting() {
        hiding?.cancel()
        when (val now = note) {
            is Note.Waiting -> {}
            is Note.Result -> note = Note.Waiting(now.milliseconds)
            null -> note = Note.Waiting(null)
        }
    }

    private fun show(result: ULong?) {
        note = Note.Result(result)
        hiding?.cancel()
        hiding = scope.launch { delay(shownFor); note = null }
    }

    companion object {
        /** Of the process: a measurement outlives the page and a rotation. */
        val shared by lazy { RoundTrip(MainScope()) }
    }
}

/** Measures with the client signed in now, one and the same throughout; a session that ended or closed is the
 *  repository's to handle, the rest is no answer. */
internal fun RoundTrip.start(repo: Repository, quiet: Boolean = false) {
    val began = repo.sessions.now
    start(began?.id, quiet) {
        if (began == null) null else withContext(Dispatchers.IO) {
            try { began.client.roundTripProbe("PING", 10000u) }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                if (e is YoException.Replaced || e is YoException.Closed) repo.command(began.id) { throw e }
                null
            }
        }
    }
}

/** A title that measures when tapped, the result beside it for two seconds: Settings' "Yodentity" and the Account page's
 *  name. It takes the room its text alone took: the 48 dp to tap and the result lie over what is around it. */
@Composable internal fun RoundTripTitle(text: String, repo: Repository, style: TextStyle = TextStyle.Default, heading: Boolean = false) {
    val trip = RoundTrip.shared
    val scope = rememberCoroutineScope()
    val shade = remember { Animatable(1f) }
    val touches = remember { MutableInteractionSource() }
    val focused by touches.collectIsFocusedAsState()
    val focus = if (focused) MaterialTheme.colorScheme.onSurface.copy(alpha = 0.1f) else Color.Transparent
    Layout({
        // Each tap dims the title for a moment, as iOS's plain button. No ripple: many quick ones pile up to a dark box.
        Text(text, Modifier.over(8.dp, 12.dp).background(focus, RoundedCornerShape(12.dp))
            .clickable(touches, indication = null, onClickLabel = stringResource(R.string.ui_round_trip), role = Role.Button) {
                trip.start(repo)
                scope.launch { shade.snapTo(0.4f); delay(60); shade.animateTo(1f, tween(150)) }
            }
            .semantics { if (heading) heading() }
            .heightIn(min = 48.dp).padding(8.dp, 12.dp).graphicsLayer { alpha = shade.value },
            style = style, maxLines = 1, onTextLayout = fitCheck(text))
        RoundTripNote(trip)
    }) { (title, note), constraints ->
        val loose = constraints.copy(minWidth = 0, minHeight = 0)
        val name = title.measure(loose)
        val beside = note.measure(loose)
        layout(name.width, name.height) {
            name.placeRelative(0, 0)
            // Beside a name that leaves it no room it covers the end of it, rather than moving the name.
            val x = (name.width + 8.dp.roundToPx()).coerceAtMost(maxOf(0, constraints.maxWidth - beside.width))
            beside.placeRelative(x, (name.height - beside.height) / 2)
        }
    }
}

/** What follows is larger by [x] and [y] on each side than the room it takes. */
private fun Modifier.over(x: Dp, y: Dp) = layout { measurable, constraints ->
    val (dx, dy) = x.roundToPx() to y.roundToPx()
    val inner = measurable.measure(constraints.offset(2 * dx, 2 * dy))
    layout(inner.width - 2 * dx, inner.height - 2 * dy) { inner.placeRelative(-dx, -dy) }
}

@Composable private fun RoundTripNote(trip: RoundTrip) {
    val note = trip.note
    // While it fades, what it said last.
    var last by remember { mutableStateOf(note) }
    if (note != null && note != last) last = note
    val alpha by animateFloatAsState(if (note == null) 0f else 1f)
    val noReply = stringResource(R.string.ui_no_reply)
    fun words(milliseconds: ULong?) = milliseconds?.let { "$it ms" } ?: noReply
    val view = LocalView.current
    val before = remember { trip.told }
    LaunchedEffect(trip.told) {
        if (trip.told != before) view.performHapticFeedback(
            if (trip.milliseconds == null) HapticFeedbackConstants.REJECT else HapticFeedbackConstants.CONFIRM)
    }
    Box(Modifier.graphicsLayer { this.alpha = alpha }.clearAndSetSemantics {
        liveRegion = LiveRegionMode.Polite
        if (note is RoundTrip.Note.Result) contentDescription = words(note.milliseconds)
    }, contentAlignment = Alignment.CenterStart) {
        when (val shown = last) {
            null -> {}
            is RoundTrip.Note.Waiting -> if (shown.last == null) CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                else Milliseconds(words(shown.last), MaterialTheme.colorScheme.primary, Modifier.alpha(0.4f))
            is RoundTrip.Note.Result -> Milliseconds(words(shown.milliseconds),
                if (shown.milliseconds == null) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.primary)
        }
    }
}

@Composable private fun Milliseconds(text: String, color: Color, modifier: Modifier = Modifier) = Text(text,
    Modifier.background(MaterialTheme.colorScheme.surfaceContainer).then(modifier), color = color, maxLines = 1,
    style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"))
