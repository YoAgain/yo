package android.os

/** In place of the platform's stub, which only throws: a test sets the time. */
object SystemClock {
    @Volatile var now = 1_000_000L
    @JvmStatic fun elapsedRealtime(): Long = now
}
