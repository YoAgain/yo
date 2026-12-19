package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

class CrashFramesTest {
    private fun number(id: Int,value: Int)=byteArrayOf((id*8).toByte(),value.toByte())
    private fun varint(value: Int): ByteArray { var n=value;val out=java.io.ByteArrayOutputStream();while(n>=128) { out.write((n and 127) or 128);n=n ushr 7 };out.write(n);return out.toByteArray() }
    private fun bytes(id: Int,value: ByteArray)=varint(id*8+2)+varint(value.size)+value
    @Test fun tombstoneKeepsOnlyCrashedThreadCodeOffsets() {
        val frame=number(1,42)+bytes(6,"/private/account/libyo.so".toByteArray())+bytes(4,"secret message".toByteArray())
        val other=number(1,5)+bytes(6,"/private/personal-name.so".toByteArray())
        val thread=bytes(4,frame)+bytes(4,other)+bytes(2,"private-thread".toByteArray())
        val tombstone=number(6,7)+bytes(16,number(1,7)+bytes(2,thread))+bytes(14,"secret abort message".toByteArray())
        assertEquals("libyo.so +0x2a",CrashFrames.nativeFrames(tombstone))
    }
    @Test fun malformedAndOversizedTombstonesAreDiscarded() {
        assertEquals("",CrashFrames.nativeFrames(byteArrayOf(0x82.toByte())))
        assertEquals("",CrashFrames.nativeFrames(ByteArray(1024*1024+1)))
    }
    @Test fun managedCrashNeverContainsMessageOrFilePath() {
        val error=IllegalStateException("private message")
        error.stackTrace=arrayOf(StackTraceElement("app.justyo.android.Repository","send","/private/name.kt",42),StackTraceElement("kotlinx.coroutines.DispatchedTask","run","secret",1))
        val (exception,frames)=CrashFrames.uncaught(error)
        assertEquals("java.lang.IllegalStateException",exception)
        assertEquals("app.justyo.android.Repository.send:42\nkotlinx.coroutines.DispatchedTask.run:1",frames)
        assertFalse(frames.contains("private message") || frames.contains("/private") || frames.contains("secret"))
    }
    // R8 renames the app's classes (and keeps their lines by -keepattributes): their frames are kept as they are, put
    // back by the build's mapping.txt. Before, only the original package names passed, and a release build sent none.
    @Test fun renamedAppFramesAndTheSystemsAreKept() {
        val error=IllegalArgumentException()
        error.stackTrace=arrayOf(StackTraceElement("a1.b","c","SourceFile",12),StackTraceElement("android.os.Handler","dispatchMessage","Handler.java",102),
            StackTraceElement("bad name/path","run","x",3))
        assertEquals("a1.b.c:12\nandroid.os.Handler.dispatchMessage:102",CrashFrames.uncaught(error).second)
    }
    // The causes too, by class only: a core error under the app's own lost which call it was.
    @Test fun theCauseChainByClassNeverItsMessage() {
        val core=uniffi.yo.YoException.Network("private hub text")
        core.stackTrace=arrayOf(StackTraceElement("uniffi.yo.FfiConverterTypeYoError","read","yo.kt",9))
        val top=IllegalStateException("private top",core)
        top.stackTrace=arrayOf(StackTraceElement("a1.b","c","SourceFile",12))
        val (exception,frames)=CrashFrames.uncaught(top)
        assertEquals("java.lang.IllegalStateException",exception)
        assertEquals("a1.b.c:12\nCaused by: uniffi.yo.YoException\$Network\nuniffi.yo.FfiConverterTypeYoError.read:9",frames)
        assertFalse(frames.contains("private"))
    }
    @Test fun aCauseLoopEnds() {
        val a=RuntimeException();val b=RuntimeException(a);a.initCause(b)
        a.stackTrace=arrayOf();b.stackTrace=arrayOf()
        assertEquals("Caused by: java.lang.RuntimeException",CrashFrames.uncaught(a).second)
    }
    // Without the line table R8 sends no real line (1.0.3: "read:32"), and mapping.txt then cannot place a frame.
    @Test fun theReleaseBuildKeepsLineNumbers() {
        val rules=java.io.File("proguard-rules.pro").readText()
        assertTrue(rules.contains("-keepattributes SourceFile,LineNumberTable"))
        assertTrue(rules.contains("-renamesourcefileattribute SourceFile"))
    }
    @Test fun anrKeepsOnlyMainThreadAppFrames() {
        val trace="""
            "main" prio=5 tid=1 Blocked
              at app.justyo.android.Repository.syncPush(Repository.kt:670)
              at android.os.Looper.loop(Looper.java:1)
              - waiting to lock <0x0abc> (a java.lang.Object) held by thread 5

            "worker" prio=5 tid=5 Runnable
              at uniffi.yo.Worker.run(Worker.kt:12)
        """.trimIndent()
        assertEquals("app.justyo.android.Repository.syncPush:670\nandroid.os.Looper.loop:1",CrashFrames.anrFrames(trace))
    }
}
