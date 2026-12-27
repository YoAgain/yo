package app.justyo.android

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import androidx.core.content.edit
import org.json.JSONArray
import org.json.JSONObject
import uniffi.oy.HttpTransport
import uniffi.yo.helpDiagnostic
import java.util.UUID

/** Code locations and class names only. Never retain exception messages, thread names, file names, paths or memory. */
internal object CrashFrames {
    private val unsafeMethod = Regex("[^A-Za-z0-9_$<>]")
    private val safeName = Regex("[A-Za-z0-9_$.]{1,200}")
    /** Any class's frame, as `Class.method:line`. The release build's classes are renamed by R8 (its mapping.txt, kept by
     *  CI, puts them back), so no package is singled out: a name of anything but code characters is left out. */
    private fun frame(owner: String,method: String,line: Int): String? =
        if(safeName.matches(owner)) "$owner.${method.replace(unsafeMethod,"").take(100)}:$line" else null
    private fun className(error: Throwable): String = error.javaClass.name.takeIf { safeName.matches(it) } ?: "Unnamed"
    /** An uncaught exception's report: its class, and its frames, each cause below them by its class and frames
     *  ("Caused by: ..."), never a message. Five deep at most, a loop ends at the first exception seen again. */
    fun uncaught(error: Throwable): Pair<String,String> {
        val lines=ArrayList<String>()
        val seen=java.util.Collections.newSetFromMap(java.util.IdentityHashMap<Throwable,Boolean>())
        var current: Throwable?=error
        var depth=0
        while(current!=null && depth<5 && seen.add(current)) {
            if(depth>0) lines+="Caused by: ${className(current)}"
            lines+=current.stackTrace.take(if(depth==0) 64 else 24).mapNotNull { frame(it.className,it.methodName,it.lineNumber) }
            current=current.cause
            depth++
        }
        return className(error) to lines.joinToString("\n")
    }
    private val traceFrame = Regex("""at ([A-Za-z0-9_$.]+)\.([^\s.()/]+)\([^()]*:(-?\d+)\)""")
    fun anrFrames(trace: String): String = trace.lineSequence().dropWhile { !it.startsWith("\"main\"") }.drop(1)
        .takeWhile { it.isNotBlank() && !it.startsWith('"') }.mapNotNull {
            val (owner,method,line)=traceFrame.matchEntire(it.trim())?.destructured ?: return@mapNotNull null
            frame(owner,method,line.toIntOrNull() ?: return@mapNotNull null)
        }.take(64).joinToString("\n")
    private data class Field(val id: Int,val number: Long=0,val bytes: ByteArray=byteArrayOf())
    // AOSP debuggerd/proto/tombstone.proto. Parse only bounded wire fields, no generated reflection or dump strings.
    private fun fields(data: ByteArray): List<Field> {
        var p=0
        fun varint(): Long { var v=0L;for(n in 0..9) { require(p<data.size);val b=data[p++].toInt() and 255;v=v or ((b and 127).toLong() shl (7*n));if(b<128) return v };error("varint") }
        val result=ArrayList<Field>()
        while(p<data.size && result.size<4096) {
            val tag=varint();val id=(tag ushr 3).toInt();require(id>0)
            when((tag and 7).toInt()) {
                0 -> result+=Field(id,varint())
                1 -> { require(p+8<=data.size);p+=8 }
                2 -> { val size=varint();require(size>=0 && size<=data.size-p);val end=p+size.toInt();result+=Field(id,bytes=data.copyOfRange(p,end));p=end }
                5 -> { require(p+4<=data.size);p+=4 }
                else -> error("wire")
            }
        }
        return result
    }
    fun nativeFrames(data: ByteArray): String = runCatching {
        require(data.size<=1024*1024)
        val tomb=fields(data);val tid=tomb.firstOrNull { it.id==6 }?.number
        val thread=tomb.filter { it.id==16 }.map { fields(it.bytes) }.firstOrNull { entry -> entry.any { it.id==1 && it.number==tid } }
        val frames=thread?.firstOrNull { it.id==2 }?.let { fields(it.bytes) }.orEmpty().filter { it.id==4 }.take(64)
        frames.mapNotNull { frame ->
            val f=fields(frame.bytes);val name=f.firstOrNull { it.id==6 }?.bytes?.toString(Charsets.UTF_8)?.substringAfterLast('/')
            // Only known packaged/system binaries; no arbitrary file names or symbols.
            val binary=name?.takeIf { it in setOf("libyo.so","libc.so","libart.so","libandroid_runtime.so","libc++_shared.so","base.apk") }
            binary?.let { "$it +0x${(f.firstOrNull { field -> field.id==1 }?.number ?: 0).toULong().toString(16)}" }
        }.joinToString("\n")
    }.getOrDefault("")
}
class CrashReports(context: Context, private val transport: HttpTransport) {
    private val context = context.applicationContext
    private val preferences = context.getSharedPreferences("crashes", Context.MODE_PRIVATE)
    private val manager = context.getSystemService(ActivityManager::class.java)
    private val off = ReportsOff(java.io.File(context.noBackupFilesDir, "reports-off"), Reserve(java.io.File(context.noBackupFilesDir, "reserve")))
        .also { it.takeOver(if (preferences.contains("enabled")) preferences.getBoolean("enabled", true) else null) }
    /**
     * When enabled, sent automatically; Settings › Status › Send Crashes turns it off (reports then stay on this phone) and forgets the
     * install id; turned on again, the next report makes a new one. Reports kept by an older build (`history` rows hold
     * only the report JSON, counted errors only their counts) are sent the same way, by the install id.
     */
    var enabled: Boolean
        get() = off.on(preferences.getBoolean("enabled", !BuildConfig.FLOSS)) && !TestLab.isRunning(context)
        set(value) {
            val turningOff = !value && (!BuildConfig.FLOSS || enabled)
            try { if (value) off.remove() else off.keep() } catch (e: Exception) {
                if (StorageFullGate.isFull(e)) Problems.report(e) else Problems.report(uniffi.yo.ProductProblem.FAILED)
                // Off still, or off for this run.
                if (value) return
            }
            preferences.edit {
                putBoolean("enabled", value)
                if (BuildConfig.FLOSS) putBoolean("asked", true)
            }
            if (turningOff) { InstallId.forget(context); save(Dropped.clear(preferences.all)) }
        }
    val asked: Boolean get() = preferences.getBoolean("asked", false) || off.there
    @Synchronized fun history(): List<String> = rows().map { it.getString("text") }.reversed()
    private fun rows(): List<JSONObject> = runCatching { val array=JSONArray(preferences.getString("history","[]"));(0 until array.length()).map { array.getJSONObject(it) } }.getOrDefault(emptyList())
    private fun payload(exception: String,termination: String,frames: String) = JSONObject()
        .put("uuid",UUID.randomUUID().toString()).put("app",BuildConfig.YO_APP).put("os","Android ${Build.VERSION.SDK_INT}")
        .put("model","Android").put("exception",exception).put("termination",termination).put("frames",frames).put("details",frames).toString()
    @Synchronized private fun retain(text: String) {
        preferences.edit(commit=true) { putString("history",JSONArray((rows()+JSONObject().put("text",text).put("sent",false)).takeLast(16)).toString()) }
    }
    @Synchronized internal fun countNotificationFallback(reason: String) {
        if (noise(reason)) return
        val day = System.currentTimeMillis() / 86_400_000L
        val key = "fallback:$day:$reason"
        val count = preferences.getLong(key, 0)
        preferences.edit(commit = true) { putLong(key, count + 1) }
    }

    /** An error report of its own (a stuck "Offline": StuckOffline), sent by [flush] with the others. */
    @Synchronized internal fun queueError(text: String) {
        preferences.edit(commit = true) { putString("errors", JSONArray((errors() + text).takeLast(16)).toString()) }
    }
    private fun errors(): List<String> = runCatching {
        val array = JSONArray(preferences.getString("errors", "[]")); (0 until array.length()).map { array.getString(it) }
    }.getOrDefault(emptyList())
    private fun flushErrors() {
        while (enabled) {
            val text = synchronized(this) { errors().firstOrNull() } ?: return
            val status = helpDiagnostic(transport, InstallId.current(context), false, text).toInt()
            // Taken, or refused for good (a 4xx but 426 and 429): done with it; else kept for the next flush.
            if (status !in 200..299 && (status !in 400..499 || status == 426 || status == 429)) return
            synchronized(this) {
                preferences.edit(commit = true) { putString("errors", JSONArray(errors().filter { it != text }).toString()) }
            }
        }
    }

    @Synchronized internal fun countStateFailure(kind: String) {
        val day = System.currentTimeMillis() / 86_400_000L
        val key = "state:$day:$kind"
        preferences.edit(commit = true) { putLong(key, preferences.getLong(key, 0) + 1) }
    }

    private fun flushCountedErrors() {
        for ((key, value) in preferences.all) {
            if (!enabled) return
            if ((!key.startsWith("fallback:") && !key.startsWith("state:")) || value !is Long) continue
            val (category, day, reason) = key.split(':', limit = 3)
            if (category == "fallback" && noise(reason)) {
                preferences.edit(commit = true) { remove(key) }
                continue
            }
            val body = JSONObject()
                .put("app", BuildConfig.YO_APP).put("os", "Android ${Build.VERSION.SDK_INT}")
                .put("model", "Android").put("domain", if (category == "state") "StateMigration" else "NotificationFallback")
                .put("place", if (category == "state") "StateDb" else "ForegroundInbox").put("code", reason)
                .put("details", "day=$day count=$value")
                .put("count", value.coerceAtMost(100_000).toString())
            var status = upload(body.toString(), crash = false)
            if (status == 400) {
                // Hubs predating counted diagnostics accept the count in details.
                body.remove("count")
                if (!enabled) return
                status = upload(body.toString(), crash = false)
            }
            if (!done(status)) return
            preferences.edit(commit = true) { remove(key) }
        }
    }

    private fun upload(text: String, crash: Boolean): Int =
        helpDiagnostic(transport, InstallId.current(context), crash, text).toInt()

    /** The reports dropped before, told once a day in one of their own ("Diagnostics"/"dropped"), kept until the hub
     *  answers it. Refused for good, it goes uncounted: never a report about itself for ever. */
    private fun flushDropped() {
        synchronized(this) { Dropped.take(preferences.all, Dropped.today())?.let(::save) }
        val told = preferences.getString(Dropped.REPORT, null) ?: return
        // Turned off meanwhile: not sent (the install id stays forgotten).
        if (!enabled) return
        val body = JSONObject()
            .put("uuid", UUID.randomUUID().toString()).put("app", BuildConfig.YO_APP).put("os", "Android ${Build.VERSION.SDK_INT}")
            .put("model", "Android").put("domain", Dropped.DOMAIN).put("code", Dropped.CODE).put("place", "CrashReports.upload")
            .put("details", told)
        val status = upload(body.toString(), crash = false)
        if (status in 200..299 || status in 400..499 && status != 426 && status != 429) {
            synchronized(this) { preferences.edit(commit = true) { remove(Dropped.REPORT) } }
        }
    }
    /** Done with a report: taken, or refused for good (a 4xx but 426 and 429), then dropped and counted (`Dropped`),
     *  never kept at the queue's head for ever. Else (no answer, 426, 429, 5xx) kept for the next flush. */
    private fun done(status: Int): Boolean {
        if (status in 200..299) return true
        if (status !in 400..499 || status == 426 || status == 429) return false
        android.util.Log.w("Yo", "diagnostics: a report dropped, the hub answered $status")
        // Turned off meanwhile: nothing counted any more.
        synchronized(this) { if (enabled) save(Dropped.add(preferences.all, Dropped.today(), status)) }
        return true
    }
    private fun save(changes: Map<String, String?>) = preferences.edit(commit = true) {
        for ((key, value) in changes) if (value == null) remove(key) else putString(key, value)
    }

    /** Uncaught managed crashes; always chain Android's original crash handler. */
    fun install() {
        synchronized(CrashReports::class.java) { if(installed) return;installed=true }
        val previous=Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread,error ->
            try { val (exception,frames)=CrashFrames.uncaught(error);retain(payload(exception,"Uncaught",frames)) }
            finally { previous?.uncaughtException(thread,error) }
        }
    }
    companion object {
        private var installed=false
        /** The one place deciding which push fallbacks are expected, never reported (as iOS's Noise): the phone
         * offline or its clock wrong (the hub's certificate not valid by its date), the update the hub asks for (426), a limit (429), the proxy with the hub away (502, 504, and the edge's 520). The notification still shows, its count is
         * discarded. A problem, reported: the hub failing (500, 503), a storage failure, one that does not decrypt. */
        internal fun noise(code: String): Boolean = when (code) {
            "network", "clock", "hubStatus/426", "hubStatus/429", "hubStatus/502", "hubStatus/504", "hubStatus/520" -> true
            // Builds before 22 Nov counted every failure as this one code; such a count left on the phone says nothing.
            "pushSyncFailed" -> true
            else -> false
        }
    }
    private fun readBounded(input: java.io.InputStream): ByteArray {
        val output=java.io.ByteArrayOutputStream();val buffer=ByteArray(8192)
        while(output.size()<=1024*1024) { val n=input.read(buffer,0,minOf(buffer.size,1024*1024+1-output.size()));if(n<0) break;output.write(buffer,0,n) }
        return output.toByteArray()
    }
    @Synchronized fun flush() {
        val through=preferences.getLong("through",0)
        val exits=manager.getHistoricalProcessExitReasons(null,0,16).filter {
            it.timestamp>through && it.reason in listOf(ApplicationExitInfo.REASON_CRASH_NATIVE,ApplicationExitInfo.REASON_ANR)
        }.sortedBy { it.timestamp }
        for(exit in exits) {
            val frames=runCatching {
                exit.traceInputStream?.use {
                    val data=readBounded(it)
                    if(exit.reason==ApplicationExitInfo.REASON_ANR) CrashFrames.anrFrames(data.toString(Charsets.UTF_8))
                    else CrashFrames.nativeFrames(data)
                }.orEmpty()
            }.getOrDefault("")
            retain(payload("${exit.reason}/${exit.status}","OS exit",frames))
            preferences.edit { putLong("through",exit.timestamp) }
        }
        if(!enabled) return
        flushDropped()
        flushCountedErrors()
        flushErrors()
        val rows=rows()
        for(row in rows) {
            if(!enabled) break
            if(row.optBoolean("sent")) continue
            if(!done(upload(row.getString("text"),crash=true))) break
            row.put("sent",true)
            preferences.edit { putString("history",JSONArray(rows).toString()) }
        }
        // Turned off while a report went out: no id may outlive the switch.
        if(!enabled) InstallId.forget(context)
    }
}

/**
 * Reports the hub refused for good, dropped from the queue: counted a day (UTC, `dropped:DAY` = "COUNT LAST") with the
 * last status, and told once a day in a report of their own ("Diagnostics"/"dropped": "N on DAY, last 4xx: X"), so a
 * refusal never hides; forgotten once that report is queued (`REPORT`). A week at most. As iOS's `Dropped`. Each gives
 * the preferences' changes (null: removed).
 */
internal object Dropped {
    const val DOMAIN = "Diagnostics"
    const val CODE = "dropped"
    /** The own report's details, waiting for the hub's answer. */
    const val REPORT = "droppedReport"
    /** The day the last own report was queued. */
    private const val TOLD = "droppedTold"
    private const val PREFIX = "dropped:"
    private const val DAYS = 7

    data class Day(val day: String, val count: Int, val last: Int)

    fun today(): String = java.time.LocalDate.now(java.time.ZoneOffset.UTC).toString()

    /** The oldest day still kept on [today]: a week by age, today included. */
    private fun oldest(today: String) = java.time.LocalDate.parse(today).minusDays(DAYS - 1L).toString()

    /** The days counted, oldest first; with [today], only those of the last week. */
    fun days(stored: Map<String, *>, today: String? = null): List<Day> = stored.mapNotNull { (key, value) ->
        if (!key.startsWith(PREFIX)) return@mapNotNull null
        val day = key.removePrefix(PREFIX)
        if (today != null && day < oldest(today)) return@mapNotNull null
        val (count, last) = (value as? String)?.split(' ')?.takeIf { it.size == 2 } ?: return@mapNotNull null
        Day(day, count.toIntOrNull() ?: return@mapNotNull null, last.toIntOrNull() ?: return@mapNotNull null)
    }.sortedBy { it.day }

    fun add(stored: Map<String, *>, day: String, status: Int): Map<String, String?> {
        val known = days(stored)
        val count = (known.firstOrNull { it.day == day }?.count ?: 0) + 1
        val changes: MutableMap<String, String?> =
            known.filter { it.day < oldest(day) }.associateTo(mutableMapOf()) { (PREFIX + it.day) to null }
        changes[PREFIX + day] = "$count $status"
        return changes
    }

    /** The own report queued, at most once a day and only with drops counted; the counts forgotten with it. */
    fun take(stored: Map<String, *>, today: String): Map<String, String?>? {
        val counted = days(stored, today)
        // One waiting for the hub's answer goes first: these counts wait for the next.
        if (counted.isEmpty() || stored[TOLD] == today || stored[REPORT] != null) return null
        val changes: MutableMap<String, String?> = stored.keys.filter { it.startsWith(PREFIX) }.associateWithTo(mutableMapOf()) { null }
        changes[TOLD] = today
        changes[REPORT] = counted.joinToString("; ") { "${it.count} on ${it.day}, last 4xx: ${it.last}" }
        return changes
    }

    /** Reports turned off: forgotten with them. */
    fun clear(stored: Map<String, *>): Map<String, String?> =
        stored.keys.filter { it.startsWith(PREFIX) || it == TOLD || it == REPORT }.associateWith { null }
}
