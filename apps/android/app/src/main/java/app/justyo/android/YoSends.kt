package app.justyo.android

import java.util.UUID
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.yo.ProductProblem
import uniffi.yo.ProductText
import uniffi.yo.YoException
import uniffi.yo.yoGoesLater

/** What a Yo needs around it ([Repository]; a test's hub, disk and clock). */
internal interface YoWays<C : Any> {
    /** Under its number; what the core handed over with it. Null: the core has or had it, nothing goes. Throws [NotNow] while
     *  no number can be taken: never without one. */
    suspend fun send(client: C, target: String, number: String): List<uniffi.yo.YoEvent>?
    /** The core has or had that one. Only reads. */
    fun has(client: C, number: String): Boolean
    /** This build is too old for the hub: nothing goes. */
    val stopped: Boolean
    /** Every step with it fails, and it counts nothing that waits. */
    fun closed(client: C): Boolean
    /** Whether something waits in the core's outbox. [mine]: here something does. */
    fun coreWaits(client: C, mine: Boolean): Boolean
    /** Whether something there goes by itself, waiting for nobody. */
    fun coreGoes(client: C): Boolean
    suspend fun deliver(client: C)
    /** The client closed: true, one is open again. */
    suspend fun reopen(): Boolean
    /** Another device has the account. */
    suspend fun replaced(began: Session<C>)
    /** None went to them from here yet: the core can not take it before the hub said who they are. */
    fun first(friend: Friend): Boolean
    /** By what a Yo was kept for: a user, a group, a name. */
    fun friend(target: String): Friend?
    /** It is with the core. [said]: what the bar says of it. */
    suspend fun went(friend: Friend, events: List<uniffi.yo.YoEvent>, began: Session<C>, client: C, said: (String) -> Unit)
    /** What followed on a Yo that went failed. */
    suspend fun after(error: Exception, began: Session<C>)
    /** Still under way after half a second: its bar says "Sending". */
    fun slow(friend: Friend)
    /** It did not go: what the bar says instead, and whether it did before. */
    fun says(friend: Friend, text: ProductText): String
    /** Whether the bar asks for a tap is looked at again. */
    fun asks(target: String)
    fun banner(problem: ProductProblem, stays: Boolean)
    fun bannerOver(problem: ProductProblem)
    fun nobodyIn(group: Friend)
}

/** A friend added: [kept] on this phone, then their first Yo begins, and only then the list goes to the hub, which may take
 *  as long as the line does. The other way round Yo ended meanwhile left the friend on the list and the Yo never sent. */
internal suspend fun <F> friendAdded(kept: suspend () -> F, yo: (F) -> Unit, stored: () -> Unit) {
    yo(kept())
    stored()
}

/** The core can give no number now: the account signed out, or what it keeps does not read. */
internal class NotNow : Exception()

/**
 * Every Yo from this phone, from the tap to its end: with the core, or "Not Sent". It has one number all the way ([UnsentYos]),
 * so whatever ends or closes in between it goes once; and it is on disk before anybody is told that it waits.
 */
internal class YoSends<C : Any>(
    private val sessions: Sessions<C>, private val unsent: UnsentYos, private val scope: CoroutineScope,
    private val ways: YoWays<C>, private val on: CoroutineDispatcher = Dispatchers.IO,
) {
    /** Sends what waits, with the client that is open then. */
    val repeater = Repeater(scope, on) { round() }
    /** A friend's Yos go one after the other: by the bar, their target is another once more than their name is known. */
    private val sending = HashMap<String, Mutex>()
    fun turn(friend: Friend) = synchronized(sending) { sending.getOrPut(friend.key) { Mutex() } }
    /** One of those kept, sent again: by itself with a network, or for a tap. */
    enum class Kept { OFFLINE, TAPPED }
    /** Yos between their tap and their end. */
    private val underway = java.util.concurrent.atomic.AtomicInteger()
    /** Whether one is on its way or goes by itself later. */
    fun goesOn(): Boolean {
        if (underway.get() > 0) return true
        val c = sessions.now?.client ?: return false
        return !ways.stopped && (unsent.offline().any { ways.friend(it) != null } || ways.coreGoes(c))
    }
    private fun clientOf(began: Session<C>) = sessions.now?.takeIf { it.id == began.id }?.client

    /** What its bar said of it ("Sent Yo", "Waiting to Send", why it did not go), for the widget; null: nothing.
     *  [tap]: the widget's, its number too. [kept]: no new one, the next of those kept for [target]. [number]: on disk already ([hold]). */
    suspend fun send(friend: Friend, began: Session<C>, tap: String? = null, kept: Kept? = null, target: String = friend.target, number: String? = null): String? {
        underway.incrementAndGet()
        try { return sendCounted(friend, began, tap, kept, target, number) } finally { underway.decrementAndGet() }
    }
    /** The first Yo to a friend about to be added, on disk as this returns: Yo ended at any moment after, it goes by itself.
     *  Its number, for [send]. Without the friend it goes nowhere. */
    fun hold(friend: Friend, began: Session<C>): String = UUID.randomUUID().toString().also { number ->
        sessions.during(began.id) { unsent.hold(friend.target, number, null) }
    }
    private suspend fun sendCounted(friend: Friend, began: Session<C>, tap: String?, kept: Kept?, target: String, before: String?): String? {
        if (kept != null) return turn(friend).withLock {
            val c = clientOf(began) ?: return null
            settle(c)
            send(c, friend, target, unsent.begin(target, kept == Kept.TAPPED) ?: return null, began, null, kept) {}
        }
        val number = before ?: tap ?: UUID.randomUUID().toString()
        // The first to somebody, or slow (no answer, a dead connection, one before it): Yo may end before it does.
        val under = Any()
        var ended = false
        var held = before != null
        val hold = scope.launch(on) {
            val first = before != null || ways.first(friend)
            if (!first) delay(HOLD_MS)
            val waits = synchronized(under) {
                if (ended) null else sessions.during(began.id) { held = true; unsent.hold(target, number, tap) }
            }
            if (waits == false) ways.asks(target)
            // The widget says so itself, on the widget. Never after its end was said.
            if (tap != null) return@launch
            if (first) delay(HOLD_MS)
            synchronized(under) { if (!ended) sessions.during(began.id) { ways.slow(friend) } }
        }
        fun ended() { synchronized(under) { ended = true }; hold.cancel() }
        try {
            return turn(friend).withLock {
                val c = clientOf(began) ?: return null
                settle(c)
                // Held as it waited here, it went with the others.
                if (synchronized(under) { held } && !unsent.has(target, number)) return null
                send(c, friend, target, number, began, tap, null, ::ended)
            }
        } finally {
            ended()
            // The widget's work stopped under it: held, it goes by itself, and nobody else would begin that.
            if (synchronized(under) { held } && unsent.has(target, number)) repeater.ask()
        }
    }
    /** In the friend's turn. */
    private suspend fun send(c: C, friend: Friend, target: String, number: String, began: Session<C>, tap: String?, kept: Kept?, ended: () -> Unit): String? {
        var said: String? = null
        sendOnce(send = {
            Lat.mark("send.begin")
            written()
            ways.send(c, target, number)
        }, failed = { e ->
            // Opening takes its time, and Yo may end in it: until then the hold keeps it.
            if (e is YoException.Closed && sessions.isNow(began)) ways.reopen()
            ended()
            said = failed(e, friend, target, number, began, tap, kept)
        }, went = { events ->
            // First of all, and nothing before it can be stopped: it is not kept any more.
            ended()
            if (sessions.isNow(began)) { unsent.done(target, number); ways.asks(target); phoneOver() }
            // Gone, or in the outbox, by a try before.
            if (events != null && sessions.isNow(began)) ways.went(friend, events, began, c) { said = it }
        }, after = { e -> if (e is YoException.Replaced) replaced(began) else ways.after(e, began) }, anew = tap != null)
        return said
    }

    private suspend fun failed(e: Exception, friend: Friend, target: String, number: String, began: Session<C>, tap: String?, kept: Kept?): String? {
        if (!sessions.isNow(began)) return null
        if (e is YoException.Replaced) { replaced(began); return null }
        val wait = waitOf(e)
        val reason = wait?.text ?: when (e) {
            is YoException.NotOnYo -> ProductText.NOT_ON_YO
            is YoException.GroupEmpty -> ProductText.GROUP_EMPTY
            is YoException.Blocked -> ProductText.BLOCKED
            else -> null
        }
        // This phone's clock or full storage: the same, for a while. Of any other failure to save it nothing could be said, and
        // nobody would know what to do: the bar asks.
        val phone = phoneInTheWay(e)
        // The core says which pass, the same on both phones.
        val passing = e is NotNow || e is YoException && yoGoesLater(e)
        // Kept first: only what is on disk may say that it waits. A reason of its own is the bar's clear end; any other Yo is
        // kept, for its time or for the bar's tap ("Not Sent · Tap to Retry"), never dropped.
        // Signed out as it was: nothing is kept for the next account, nor told.
        val waits = sessions.during(began.id) { when {
            reason != null -> { unsent.done(target, number); false }
            kept != null -> unsent.stays(target, passing, kept == Kept.TAPPED, phone != null)
            else -> unsent.add(target, number, tap, passing, phone != null)
        } } ?: return null
        ways.asks(target)
        // Of one that waited, that it still does is told already.
        val told = waits && kept == Kept.OFFLINE
        var said: String? = null
        sessions.during(began.id) {
            said = (reason ?: if (waits) ProductText.WAITING_TO_SEND else ProductText.NOT_SENT).let { if (told) null else ways.says(friend, it) }
            if (e is YoException.GroupEmpty) { ways.nobodyIn(friend); return@during }
            phoneOver()
            // Why. "Not Sent" for one that waits would ask for a second one; what the person has to set right for it stays said.
            if (waits && phone != null) { phoneSaid = phone; ways.banner(phone, true) }
            else if (wait == null && !told) ways.banner(when {
                waits -> Problems.problemOf(e).let { if (it == ProductProblem.NO_CONNECTION || it == ProductProblem.FAILED) ProductProblem.WAITING else it }
                passing && unsent.full -> ProductProblem.STORAGE_FULL
                else -> Problems.problemOf(e).let { if (it == ProductProblem.FAILED) ProductProblem.NOT_SENT else it }
            }, false)
            repeater.ask()
        }
        return said
    }
    private suspend fun replaced(began: Session<C>) = withContext(NonCancellable) { ways.replaced(began) }

    /** What the banner says of this phone for as long as a kept Yo waits for it. */
    @Volatile private var phoneSaid: ProductProblem? = null
    private fun phoneOver() { if (!unsent.phoneInTheWay()) phoneSaid?.let { phoneSaid = null; ways.bannerOver(it) } }

    /** Those kept here that the core has: Yo ended, or the work was stopped, before it was heard. All of them before the first new number, which makes the
     *  core forget those over an hour old: one forgotten would go a second time. */
    private fun settle(c: C) {
        for ((target, numbers) in unsent.numbers()) for (number in numbers) if (ways.has(c, number)) { unsent.done(target, number); ways.asks(target) }
    }

    private fun written() { if (!unsent.settled()) throw if (unsent.full) YoException.Save("Full") else NotNow() }
    /** Before the core takes a new number by another way ("Send Again"), as before each Yo here. Throws: not now. */
    fun ready(c: C) { settle(c); written() }

    /** The [repeater]'s: false once nothing waits. What fails is tried again; the banner says "Waiting to Send". */
    private suspend fun round(): Boolean {
        val began = sessions.now ?: return false
        if (ways.stopped) return false
        try {
            phoneOver()
            val mine = unsent.offline().any { ways.friend(it) != null }
            val core = ways.coreWaits(began.client, mine)
            if (ways.closed(began.client)) throw YoException.Closed()
            if (!mine && !core) return false
            for (target in unsent.offline()) retry(target, Kept.OFFLINE)
            if (core) clientOf(began)?.let { ways.deliver(it) }
        } catch (_: YoException.Closed) { ways.reopen() } catch (_: YoException.Replaced) { replaced(began); return false }
        return true
    }
    /** A tap: what waits for one at [target] goes now, no new Yo. */
    suspend fun retry(target: String) = retry(target, Kept.TAPPED)
    private suspend fun retry(kept: String, how: Kept) {
        val began = sessions.now ?: return
        val friend = ways.friend(kept) ?: return
        val target = friend.target
        val tapped = how == Kept.TAPPED
        if (target != kept) unsent.moved(kept, target)
        // Kept while only the name was known; the bar's tap comes with the user.
        else if (tapped && friend.group == null && friend.name != target) unsent.moved(friend.name, target)
        try {
            unsent.sendAgain(target, tapped) {
                if (tapped) ways.asks(target)
                send(ways.friend(target) ?: friend, began, kept = how, target = target)
            }
        } finally { if (tapped) ways.asks(target) }
    }

    private companion object {
        /** Most Yos but a first one are with the core long before: nothing is written for them. */
        const val HOLD_MS = 500L
    }
}
