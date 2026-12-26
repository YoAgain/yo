package app.justyo.android

import android.app.Activity
import androidx.activity.compose.LocalActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.withResumed
import java.util.WeakHashMap
import kotlin.coroutines.resume
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine

/** Whether the recent apps may show Yo's picture: not while a recovery key is on the screen, nor until one without it was
 *  drawn. All on the main thread. */
internal class RecentsPicture(private val allow: (Boolean) -> Unit) {
    private var keys = 0
    fun keyShown() { if (keys++ == 0) allow(false) }
    /** [drawnWithout] returns once the screen, in front, was drawn without the key. */
    suspend fun keyGone(drawnWithout: suspend () -> Unit) {
        drawnWithout()
        if (--keys == 0) allow(true)
    }
}

private val pictures = WeakHashMap<Activity, RecentsPicture>()

/** Beside a recovery key on the screen (with [drawnWithFocus]). Leaving Yo hides the key, but Android takes its picture before that is drawn. The
 *  person's own screenshots still work: some keep the key that way. */
@Composable internal fun KeyNotInRecents() {
    val activity = LocalActivity.current ?: return
    DisposableEffect(activity) {
        // Not held by the map's value: it would keep the activity.
        val held = java.lang.ref.WeakReference(activity)
        val picture = pictures.getOrPut(activity) { RecentsPicture { held.get()?.setRecentsScreenshotEnabled(it) } }
        picture.keyShown()
        onDispose { (activity as? LifecycleOwner)?.lifecycleScope?.launch { picture.keyGone { activity.drawnInFront() } } }
    }
}

/** Drawn only while its window has the focus. Opened from Yo, the recent apps show no picture but Yo itself, still resumed:
 *  only the focus is gone. */
@Composable internal fun Modifier.drawnWithFocus(): Modifier {
    val window = LocalWindowInfo.current
    return drawWithContent { if (window.isWindowFocused) drawContent() }
}

private suspend fun Activity.drawnInFront() {
    val lifecycle = (this as LifecycleOwner).lifecycle
    do {
        lifecycle.withResumed {}
        repeat(3) { suspendCancellableCoroutine { next -> window.decorView.postOnAnimation { next.resume(Unit) } } }
    } while (!lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
}
