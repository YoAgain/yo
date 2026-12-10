package app.justyo.android

/**
 * One install's record of its latest registration and the keys of previous never-fetched devices still to
 * remove (keys, not numbers: the hub gives a number again to another device).
 */
data class OwnDeviceRecord(
    val userId: String,
    val deviceKey: String,
    val fetched: Boolean,
    val pendingRemove: List<String>,
) {
    fun encode(): ByteArray {
        val pending = pendingRemove.joinToString(",")
        val text = "$userId\n$deviceKey\n${if (fetched) 1 else 0}\n$pending"
        return text.toByteArray(Charsets.UTF_8)
    }

    companion object {
        fun decode(bytes: ByteArray): OwnDeviceRecord? {
            val lines = bytes.toString(Charsets.UTF_8).split('\n')
            if (lines.size < 3) return null
            val userId = lines[0]
            val deviceKey = lines[1]
            val fetched = when (lines[2]) {
                "1" -> true
                "0" -> false
                else -> return null
            }
            val pending = lines.getOrNull(3).orEmpty()
                .split(',')
                .filter { it.isNotEmpty() }
            return OwnDeviceRecord(userId, deviceKey, fetched, pending)
        }
    }
}

sealed class OwnDeviceRemovalResult {
    /** Removed, or permanently gone/invalid (404/400): drop from the queue. */
    data object Done : OwnDeviceRemovalResult()
    /** Transient failure (offline, 5xx): keep for the next start. */
    data class Retry(val reason: String) : OwnDeviceRemovalResult()
    /** This device itself was replaced or closed: stop trying. */
    data object Stop : OwnDeviceRemovalResult()
}

/**
 * Per-install tracking of this install's own device registration (stored in `Vault`, preserved across sign-out).
 * Re-registering the same account queues its previous device for best-effort removal only if this install registered
 * it and it never completed an inbox fetch.
 */
class OwnDeviceCleanup(
    private val read: () -> ByteArray?,
    private val write: (ByteArray) -> Unit,
) {
    private val lock = Any()

    private fun loadLocked(): OwnDeviceRecord? = read()?.let(OwnDeviceRecord::decode)
    private fun saveLocked(record: OwnDeviceRecord) { write(record.encode()) }

    fun onRegistered(userId: String, deviceKey: String): List<String> = synchronized(lock) {
        val prev = loadLocked()
        val pending = mutableListOf<String>()
        if (prev != null && prev.userId == userId) {
            if (prev.deviceKey == deviceKey) {
                return@synchronized prev.pendingRemove
            }
            prev.pendingRemove.filterTo(pending) { it != deviceKey }
            if (!prev.fetched && prev.deviceKey !in pending) {
                pending.add(prev.deviceKey)
            }
        }
        val next = OwnDeviceRecord(userId, deviceKey, fetched = false, pendingRemove = pending)
        saveLocked(next)
        pending.toList()
    }

    fun markFetched(userId: String, deviceKey: String) {
        synchronized(lock) {
            val record = loadLocked() ?: return
            if (record.userId == userId && record.deviceKey == deviceKey && !record.fetched) {
                saveLocked(record.copy(fetched = true))
            }
        }
    }

    fun hasPending(userId: String): Boolean = synchronized(lock) {
        val record = loadLocked() ?: return false
        record.userId == userId && record.pendingRemove.isNotEmpty()
    }

    fun cleanup(
        userId: String,
        currentKey: String,
        remove: (String) -> OwnDeviceRemovalResult,
    ): List<Pair<String, String>> {
        val queued = synchronized(lock) {
            val record = loadLocked()
            if (record != null && record.userId == userId) record.pendingRemove else emptyList()
        }
        if (queued.isEmpty()) return emptyList()
        val remaining = mutableListOf<String>()
        val errors = mutableListOf<Pair<String, String>>()
        var stopped = false
        for (key in queued) {
            if (key == currentKey) continue
            if (stopped) {
                remaining.add(key)
                continue
            }
            when (val outcome = remove(key)) {
                OwnDeviceRemovalResult.Done -> {}
                is OwnDeviceRemovalResult.Retry -> {
                    remaining.add(key)
                    errors.add(key to outcome.reason)
                }
                OwnDeviceRemovalResult.Stop -> { remaining.add(key); stopped = true }
            }
        }
        synchronized(lock) {
            val record = loadLocked()
            if (record != null && record.userId == userId) {
                val finished = queued.toSet() - remaining.toSet()
                val updated = record.pendingRemove.filterTo(mutableListOf()) { it !in finished && it != currentKey }
                for (n in remaining) if (n !in updated) updated.add(n)
                saveLocked(record.copy(pendingRemove = updated))
            }
        }
        return errors
    }

    companion object {
        const val KEY = "own-device"
        const val REMOVED_INACTIVE_KEY = "removed-inactive"
        const val REMOVED_INACTIVE_MESSAGE =
            "This device was removed because it wasn't used for a long time. Link it again from your other device."
        const val REPLACED_MESSAGE = "Your account is in use on another device."

        fun replacedMessage(inactive: Boolean): String =
            if (inactive) REMOVED_INACTIVE_MESSAGE else REPLACED_MESSAGE
    }
}
