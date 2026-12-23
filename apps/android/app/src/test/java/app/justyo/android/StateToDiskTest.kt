package app.justyo.android

import java.io.File
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** The state of a sign-in on the disk at once (`stateToDisk`): a power cut right after it locked the account out. */
class StateToDiskTest {
    @get:Rule val folder = TemporaryFolder()
    private fun state(vararg endings: String): File {
        endings.forEach { File(folder.root, "yo-state-v3.sqlite$it").writeText("x") }
        return File(folder.root, "yo-state-v3.sqlite")
    }

    /** The log, then its folder; never the database or its index, whose locks a close would drop. */
    @Test fun theLogAndItsFolderAreSyncedAndNothingElse() {
        val synced = mutableListOf<File>()
        stateToDisk(state("", "-wal", "-shm")) { synced += it }
        assertEquals(listOf(File(folder.root, "yo-state-v3.sqlite-wal"), folder.root), synced)
    }

    @Test fun withoutALogOnlyTheFolder() {
        val synced = mutableListOf<File>()
        stateToDisk(state("")) { synced += it }
        assertEquals(listOf(folder.root), synced)
    }

    /** A sync the disk refuses ends no sign-in, and the folder still gets its own. */
    @Test fun aFailedSyncIsNoFailedSignIn() {
        var tries = 0
        stateToDisk(state("", "-wal")) { tries++; throw IOException("disk") }
        assertEquals(2, tries)
    }

    @Test fun realFilesAreSynced() {
        val database = state("", "-wal")
        stateToDisk(database)
        assertEquals("x", File(database.path + "-wal").readText())
    }
}
