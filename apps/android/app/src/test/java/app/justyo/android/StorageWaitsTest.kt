package app.justyo.android

import java.io.File
import java.io.IOException
import java.nio.file.Files
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.YoException

/** This phone's storage in the way of the account (full, `Io/4618`): what is saved stays, nobody is signed in anew, and it
 *  goes on by itself, however long it lasts. */
class StorageWaitsTest {
    private val full = listOf(YoException.Save("Full"), YoException.Save("Io/4618"), YoException.Save("Io/4874"), YoException.Save("Busy"),
        IOException("write failed: ENOSPC (No space left on device)"), IOException("read failed: EIO (I/O error)"))
    private val forGood = listOf(YoException.Save("InvalidDatabase"), YoException.State(), YoException.Replaced(), IllegalStateException("no key"))

    @Test fun onlyTheStorageIsWaitedFor() {
        full.forEach { assertTrue("$it", storageInTheWay(it)) }
        forGood.forEach { assertFalse("$it", storageInTheWay(it)) }
    }

    /** Opened again and again for ten minutes, each failure another one, then there is room. */
    @Test fun itGoesOnByItselfHoweverLongItLasts() = runBlocking {
        var waited = 0L; var tries = 0; var shown = AppState(loading = true, username = "ANN")
        val opened = untilStorage(waits = { shown = shown.storageInTheWay("Phone Storage Full") }, pause = { waited += it; assertTrue("soon again", it <= 5_000) }) {
            if (waited < 600_000) {
                if (tries > 0) assertTrue("said, and nobody signed out", shown.storageWaits && !shown.broken && !shown.loading && shown.username == "ANN")
                throw full[tries++ % full.size]
            }
            "the same account"
        }
        assertEquals("the same account", opened)
        assertTrue("$tries tries", tries > 100)
    }

    @Test fun whatIsNotTheStorageIsToldAtOnce() {
        for (error in forGood + CancellationException("left")) {
            var tries = 0
            val thrown = runCatching { runBlocking { untilStorage(waits = { fail("nothing to wait for") }, pause = {}) { tries++; throw error } } }.exceptionOrNull()
            assertEquals(1, tries)
            assertEquals(error::class, thrown!!::class)
        }
    }

    /** The one sign-in of an older install: its state is gone by then, so a full phone must not drop it. */
    @Test fun aKeptSignInSurvivesAFullPhone() {
        full.forEach { assertTrue("$it", Repository.keepsPendingSignIn(it as Exception)) }
        assertFalse(Repository.keepsPendingSignIn(YoException.NotOnYo()))
    }

    @Test fun aStateThatDoesNotOpenGoesAsideWhole() {
        val dir = Files.createTempDirectory("aside").toFile()
        try {
            val names = listOf("yo-state-v3.sqlite", "yo-state-v3.sqlite-wal", "yo-state-v3.sqlite-shm")
            val files = names.map { name -> File(dir, name).apply { writeText(name) } }
            // Nowhere to put it: every file stays where it was.
            File(dir, "yo-aside").writeText("in the way")
            assertThrows(IOException::class.java) { moveAside(files, dir) }
            assertTrue(files.all { it.readText() == it.name })
            File(dir, "yo-aside").delete()
            // One of them does not move: none does.
            assertThrows(IOException::class.java) { moveAside(files + File(dir, "not-there"), dir) }
            assertTrue(files.all { it.readText() == it.name })
            moveAside(files, dir)
            val place = File(dir, "yo-aside").listFiles()!!.single()
            assertEquals(names.toSet(), place.list()!!.toSet())
            assertTrue(files.none { it.exists() } && names.all { File(place, it).readText() == it })
        } finally { dir.deleteRecursively() }
    }

    /** Seen on a full emulator: WorkManager threw at each start, before the account was looked at, and Yo ended. */
    @Test fun workManagerWithoutRoomDoesNotEndYo() {
        assertTrue(workStorageInTheWay(android.database.sqlite.SQLiteFullException::class.java))
        assertTrue(workStorageInTheWay(android.database.sqlite.SQLiteDiskIOException::class.java))
        assertFalse(workStorageInTheWay(android.database.sqlite.SQLiteDatabaseCorruptException::class.java))
        assertFalse(workStorageInTheWay(IllegalStateException("not initialized", RuntimeException())))
    }

    @Test fun aFolderIsAskedForRoom() {
        val dir = Files.createTempDirectory("room").toFile()
        assertTrue(dir.hasRoom())
        assertEquals("nothing left", 0, dir.list()!!.size)
        dir.delete()
        assertTrue("not there says nothing about room", dir.hasRoom())
    }
}
