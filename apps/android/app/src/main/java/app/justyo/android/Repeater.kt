package app.justyo.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** Sends what waits again after a second, then less and less often (up to 30 s), until a [round] says nothing waits any
 *  more. One at a time; whoever [ask]s while it is about to end is not missed: it looks once more. */
internal class Repeater(private val scope: CoroutineScope, private val on: CoroutineDispatcher = Dispatchers.IO, private val round: suspend () -> Boolean) {
    private var job: Job? = null
    private var asked = false
    private val wake = Channel<Unit>(Channel.CONFLATED)

    /** Something waits, maybe. */
    @Synchronized fun ask() {
        asked = true
        if (job?.isActive == true) return
        lateinit var mine: Job
        mine = scope.launch(on, CoroutineStart.LAZY) { loop { mine } }
        job = mine
        mine.start()
    }
    /** A network came, Yo is in front, the hub answers again, or a tap: at once, not after the wait. */
    fun now() { wake.trySend(Unit); ask() }
    @Synchronized fun stop() { job?.cancel(); job = null; asked = false }

    private suspend fun loop(mine: () -> Job) {
        var pause = 1000L
        while (true) {
            synchronized(this) { asked = false }
            val more = try { round() } catch (e: CancellationException) { throw e } catch (_: Exception) { true }
            if (!more) { if (over(mine())) return else continue }
            val woken = withTimeoutOrNull(pause) { wake.receive() } != null
            pause = if (woken) 1000 else (pause * 2).coerceAtMost(30_000)
        }
    }
    /** Ended, unless asked meanwhile: in one step with [ask]. */
    @Synchronized private fun over(mine: Job): Boolean {
        if (job !== mine) return true
        if (asked) return false
        job = null
        return true
    }
}
