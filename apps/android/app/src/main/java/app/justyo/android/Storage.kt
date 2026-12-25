package app.justyo.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.nio.channels.FileChannel
import java.nio.file.StandardOpenOption
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import uniffi.yo.LegacyIdentity
import uniffi.yo.LegacySource
import uniffi.yo.StateDb
import uniffi.yo.legacyIdentity
import uniffi.yo.StateDiagnostics
import uniffi.yo.YoClient
import uniffi.yo.YoContact
import uniffi.yo.YoContactPage
import uniffi.yo.YoFriend
import uniffi.yo.YoFriendPage

/** Named secrets kept on this phone: the vault, or a test's map. */
interface Secrets {
    fun read(name: String): ByteArray?
    fun write(name: String, value: ByteArray)
    fun delete(name: String)
    /** The names kept. */
    fun names(): List<String>
}

/** Every caller runs on Dispatchers.IO. A failed read is never treated as an empty vault. */
class Vault(private val context: Context) : Secrets {
    private val directory by lazy { File(context.noBackupFilesDir, "vault").apply { mkdirs() } }
    private val keys by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }
    private val alias = "yo.wrap.v1"
    private fun wrappingKey(): SecretKey {
        (keys.getKey(alias, null) as? SecretKey)?.let { return it }
        // A missing key with existing ciphertext requires recovery, never replacement.
        check(directory.listFiles().orEmpty().isEmpty()) { context.getString(R.string.keystore_missing) }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
            generateKey()
        }
    }
    @Synchronized override fun read(name: String): ByteArray? {
        val file = File(directory, name)
        if (!file.exists() && !File(directory, "$name.bak").exists()) return null
        val data = AtomicFile(file).readFully()
        require(data.size >= 29) { context.getString(R.string.vault_damaged) }
        return Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.DECRYPT_MODE, wrappingKey(), GCMParameterSpec(128, data.copyOfRange(0, 12)))
            updateAAD(name.toByteArray())
            doFinal(data, 12, data.size - 12)
        }
    }
    @Synchronized override fun write(name: String, value: ByteArray) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, wrappingKey())
        cipher.updateAAD(name.toByteArray())
        atomicWrite(File(directory, name), cipher.iv + cipher.doFinal(value))
    }
    @Synchronized fun secret(name: String): ByteArray = read(name) ?: randomBytes(32).also { write(name, it) }
    /** As `read` finds it: a write cut off leaves only the copy. */
    @Synchronized fun has(name: String) = File(directory, name).exists() || File(directory, "$name.bak").exists()
    @Synchronized override fun delete(name: String) = AtomicFile(File(directory, name)).delete()
    @Synchronized override fun names(): List<String> =
        directory.listFiles().orEmpty().map { it.name.removeSuffix(".bak") }.distinct()
    /** Signed out: everything but what outlives an account on this phone (`KEPT`). */
    @Synchronized fun clear() { directory.listFiles().orEmpty().filterNot { keeps(it.name) }.forEach { it.delete() } }

    companion object {
        /**
         * The state key; the one-time sign-in still to finish and the hub storage key of a converted account it
         * signs in with; a replaced account, and what is to be said of it (`ReplacedNote`); a Block Store change still to make; "Back up to Google" turned off; the
         * install id (`InstallId`), which belongs to this phone, not to an account; that the install's referrer was read;
         * and (by their prefix, `keeps`) a sign-out's state keys, kept with its state aside until the hub stopped
         * waking this phone (`PushOff`).
         */
        val KEPT = setOf("state-key", "migration", "migration-storage", "left", "synced-pending", "google-backup", InstallId.NAME,
            Repository.REFERRER_READ, OwnDeviceCleanup.KEY, OwnDeviceCleanup.REMOVED_INACTIVE_KEY, ReplacedNote.KEY)
        /** Whether `clear` leaves the entry (or its backup copy) in place. */
        fun keeps(name: String) = name.removeSuffix(".bak").let { it in KEPT || it.startsWith(PushOff.KEY) }
    }
}

/**
 * The random install id that help (support thread, reports, crash and error reports) is sent by, never by the account.
 * It stays on this phone alone (the vault: no backup, no transfer) and never goes with an account request. Send Crashes
 * off forgets it; the next use makes a new one. Callers run on Dispatchers.IO.
 */
object InstallId {
    const val NAME = "install-id"
    @Synchronized fun current(context: Context): String =
        existing(context) ?: uniffi.oy.newInstallId().also { Vault(context).write(NAME, it.toByteArray()) }
    /** The id if one was made, without making one (reading a thread that cannot exist yet). */
    @Synchronized fun existing(context: Context): String? = Vault(context).read(NAME)?.toString(Charsets.UTF_8)
    @Synchronized fun forget(context: Context) { Vault(context).delete(NAME) }
}

fun randomBytes(size: Int) = ByteArray(size).also { SecureRandom().nextBytes(it) }
fun atomicWrite(file: File, data: ByteArray) {
    file.parentFile?.mkdirs()
    val atomic = AtomicFile(file)
    val stream = atomic.startWrite()
    // `finishWrite` only logs a sync that failed, and puts the file in place all the same.
    try { stream.write(data); stream.fd.sync(); atomic.finishWrite(stream) } catch (error: Exception) { atomic.failWrite(stream); throw error }
}

/**
 * The state's last commits onto the disk: on Android they are only in the write-ahead log, which the system writes when
 * it likes. A phone that lost its power seconds after signing in had an empty state left ("Account state missing"), and
 * a new account's only key was gone. The database itself is never opened here: closing it would drop SQLite's locks.
 * A sync that fails takes no sign-in back: it is as safe then as it was before.
 */
internal fun stateToDisk(database: File, sync: (File) -> Unit = ::syncFile) {
    val log = File(database.path + "-wal")
    if (log.exists()) runCatching { sync(log) }
    database.parentFile?.let { folder -> runCatching { sync(folder) } }
}
private fun syncFile(file: File) = FileChannel.open(file.toPath(), StandardOpenOption.READ).use { it.force(true) }

/**
 * The account's state: one SQLite database in the core's current schema. An older install's files are read once for
 * its key material (`legacy`) and removed once its sign-in is kept in the vault (`Repository.migrate`).
 */
class CoreState(context: Context, private val diagnostics: StateDiagnostics) {
    private val dir = context.noBackupFilesDir
    val path = File(dir, "yo-state-v3.sqlite")
    private var db: StateDb? = null

    fun exists(): Boolean = path.exists()

    private fun old() = dir.listFiles().orEmpty().filter { it.name.startsWith("yo-state") && !it.name.startsWith("yo-state-v3") }

    fun hasOld(): Boolean = old().isNotEmpty()

    /** The old install's key material (its tables database, else its state file), under its state key. */
    fun legacy(key: ByteArray?): LegacyIdentity? = legacyIdentity(listOf(File(dir, "yo-state.sqlite") to 3.toUByte(),
        File(dir, "yo-state") to 0.toUByte()).map { (file, format) -> LegacySource(file.path, format, listOfNotNull(key), false) })

    fun deleteOld() = old().forEach { it.delete() }

    /** The old install's files no key was found in: aside, never deleted. Throws when they do not move. */
    fun setOldAside() = moveAside(old(), dir)

    @Synchronized fun database(key: ByteArray): StateDb =
        db ?: StateDb.openFresh(path.path, key, diagnostics).also { db = it }

    /** What the core committed is on the disk now, not some 30 s later (`stateToDisk`). */
    fun toDisk() = stateToDisk(path)

    /** The state that does not open, for a sign-in anew: aside, whole (its key stays, `Vault.KEPT`), never deleted. Throws
     *  when it does not move; then it stays. */
    fun setAside() {
        synchronized(this) { db = null }
        moveAside(dir.listFiles().orEmpty().filter { it.name.startsWith("yo-state-v3") }, dir)
    }

    fun delete(key: ByteArray?) {
        if (key != null && exists()) runCatching { database(key).clear() }
        synchronized(this) { db = null }
        dir.listFiles().orEmpty().filter { it.name.startsWith("yo-state-v3") }.forEach { it.delete() }
    }
}

/** [files] into a folder of their own under `yo-aside`, all or none: a database never parts from its write-ahead log. */
internal fun moveAside(files: List<File>, dir: File) {
    if (files.isEmpty()) return
    val place = File(File(dir, "yo-aside"), java.util.UUID.randomUUID().toString())
    if (!place.mkdirs()) throw java.io.IOException()
    val moved = mutableListOf<File>()
    for (file in files) {
        if (file.renameTo(File(place, file.name))) { moved += file; continue }
        moved.forEach { File(place, it.name).renameTo(it) }
        place.delete()
        throw java.io.IOException()
    }
}

/**
 * Sign-out's "stop waking this phone": the signed-out device's push registration cleared at the hub, confirmed
 * (`YoClient.pushOff`, as iOS's `PushOff`). Not confirmed at once (offline, the hub away): the state's files are kept
 * aside (`yo-pushoff/`, one entry per sign-out, never opened as an account) with their key, and ask again
 * (`pushOffParked`) at the next start, network and push until the hub confirms. Else the hub kept waking the
 * signed-out phone for every Yo.
 */
class PushOff(dir: File, private val vault: Secrets, private val diagnostics: StateDiagnostics) {
    private val folder = File(dir, "yo-pushoff")

    /** The entries complete: one snapshot file each (written under a partial name, then moved into place). */
    private fun entries(): List<String> = folder.listFiles().orEmpty()
        .map { it.name }.filter { it.endsWith(ENTRY) }.map { it.removeSuffix(ENTRY) }

    /** An entry to ask with, or what a cut-off park left (`tidy`): `retry` has something to do. */
    val pending: Boolean get() = entries().isNotEmpty() || folder.listFiles().orEmpty().any { it.name.endsWith(PARTIAL) } ||
        runCatching { vault.names().any { it.startsWith(KEY) } }.getOrDefault(false)

    /**
     * A consistent snapshot of the state (`state`: its database; `stateSnapshot`, one read transaction) as a new entry,
     * its client shut, before the sign-out deletes it; earlier sign-outs' entries stay. The snapshot under a partial
     * name, its key, then moved into place: a retry never reads half an entry.
     */
    @Synchronized fun park(state: File, key: ByteArray): Boolean {
        val id = java.util.UUID.randomUUID().toString()
        val writing = File(folder, "$id$PARTIAL")
        return runCatching {
            folder.mkdirs()
            tidy()
            uniffi.yo.stateSnapshot(state.path, writing.path)
            vault.write(KEY + id, key)
            check(writing.renameTo(File(folder, "$id$ENTRY")))
            true
        }.getOrElse { remove(id); false }
    }

    @Synchronized private fun remove(id: String) {
        for (end in listOf("", "-journal", "-wal", "-shm")) File(folder, "$id$ENTRY$end").delete()
        File(folder, "$id$PARTIAL").delete()
        vault.delete(KEY + id)
    }

    /** What a park cut off left: partial files, and keys of no entry. */
    private fun tidy() {
        folder.listFiles().orEmpty().filter { it.name.endsWith(PARTIAL) }.forEach { it.delete() }
        val ids = entries().toSet()
        vault.names().filter { it.startsWith(KEY) && it.removePrefix(KEY) !in ids }.forEach { vault.delete(it) }
    }

    /** Each entry asks again; each goes once the hub confirmed (or it never will). On Dispatchers.IO. */
    @Synchronized fun retry(transport: uniffi.oy.HttpTransport) {
        tidy()
        for (id in entries()) {
            val key = try { vault.read(KEY + id) } catch (_: Exception) { continue } // not readable now: later
                ?: run { remove(id); null } ?: continue // no key: it never opens
            val db = try { StateDb.openFresh(File(folder, "$id$ENTRY").path, key, diagnostics) }
                catch (_: uniffi.yo.YoException.State) { remove(id); continue } // not this key's state
                catch (_: Exception) { continue } // not readable now: later
            if (uniffi.yo.pushOffParked(transport, db, key)) remove(id)
        }
    }

    companion object {
        /** An entry's key in the vault, by the entry's id; kept through the vault's clearing (`Vault.keeps`). */
        const val KEY = "pushoff-key-"
        private const val ENTRY = ".sqlite"
        private const val PARTIAL = ".part"
    }
}

private val PAGE_SIZE: UInt = 200u

/** Contacts read page by page, never asking the core for the whole list at once; throws on any page read error. */
fun allContacts(c: YoClient): List<YoContact> {
    val result = mutableListOf<YoContact>()
    var after: String? = null
    while (true) {
        val page: YoContactPage = c.contactsPage(after, PAGE_SIZE)
        result += page.contacts
        val next = page.next ?: break
        if (next == after) break
        after = next
    }
    return result
}

/** Stored friends read page by page, never asking the core for the whole list at once; throws on any page read error. */
fun allFriends(c: YoClient): List<YoFriend> {
    val result = mutableListOf<YoFriend>()
    var after: String? = null
    while (true) {
        val page: YoFriendPage = c.friendsPage(after, PAGE_SIZE)
        result += page.friends
        val next = page.next ?: break
        if (next == after) break
        after = next
    }
    return result
}
