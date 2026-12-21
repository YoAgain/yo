package app.justyo.android

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/** Whose client, whose number, whose sign-out: one account signed out while its work still runs, another signed in. */
class SessionTest {
    /** The inbox's poll of the first account ends with its hub's `410` once the second is signed in (`listen`, a push). */
    @Test fun anEndedPollSignsOutNobodyElse() = runBlocking {
        val sessions = Sessions<String>()
        var out = 0
        suspend fun signOut(only: Session<String>?) = sessions.signOut(only) { sessions.end(); out++ }
        sessions.begin("A")
        val began = sessions.now!!
        val answer = CompletableDeferred<Unit>()
        val poll = async { answer.await(); signOut(only = began) }
        yield()
        signOut(only = null)
        sessions.begin("B")
        answer.complete(Unit); poll.await()
        assertEquals("B", sessions.now?.client)
        assertEquals(1, out)
        signOut(only = sessions.now)
        assertNull("its own 410", sessions.now)
    }

    /** The `410` comes while the sign-in of the next one has the account's turn: looked at after it, not before. */
    @Test fun theSessionIsLookedAtInTheAccountsTurn() = runBlocking {
        val sessions = Sessions<String>()
        sessions.begin("A")
        val began = sessions.now!!
        sessions.turn.lock()
        val late = async { sessions.signOut(began) { sessions.end() } }
        yield()
        sessions.end(); sessions.begin("B")
        sessions.turn.unlock(); late.await()
        assertEquals("B", sessions.now?.client)
    }

    /** Read while accounts change, a client never comes with another one's number. */
    @Test fun aClientNeverComesWithAnothersNumber() {
        val sessions = Sessions<Long>()
        val over = AtomicBoolean()
        val wrong = AtomicBoolean()
        val reader = thread { while (!over.get()) sessions.now?.let { if (it.id != it.client) wrong.set(true) } }
        for (id in 1L..200_000L) { sessions.begin(id); if (id % 3 == 0L) sessions.end() }
        over.set(true); reader.join()
        assertEquals(false, wrong.get())
    }

    @Test fun aClientOpenedAgainIsTheSameSession() {
        val sessions = Sessions<String>()
        sessions.begin("A")
        val began = sessions.now!!
        sessions.reopened("A again")
        assertEquals(true, sessions.isNow(began))
        assertSame("A again", sessions.now?.client)
        sessions.end(); sessions.reopened("A late")
        assertNull("signed out meanwhile: stays so", sessions.now)
    }
}
