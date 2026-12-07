package app.justyo.android

import org.junit.Assert.*
import org.junit.Test

class StuckOfflineTest {
    private var now = 1_800_000_000_000L
    private val trail = OfflineTrail(30) { now }

    @Test fun keepsTheLastEventsOneShortLineEach() {
        for (i in 1..40) trail.note("event $i")
        assertEquals(30, trail.entries().size)
        assertEquals("event 11", trail.entries().first().text)
        trail.note("two\nlines\t" + "x".repeat(300))
        assertFalse(trail.entries().last().text.contains('\n') || trail.entries().last().text.contains('\t'))
        assertEquals(120, trail.entries().last().text.length)
    }

    @Test fun routesWithoutIds() {
        assertEquals("GET v1/inbox wait=25", OfflineTrail.route("GET", "/v1/inbox?wait=25"))
        assertEquals("GET v1/inbox wait=0", OfflineTrail.route("GET", "/v1/inbox?split=1&wait=0"))
        assertEquals("GET v1/inbox wait=25", OfflineTrail.route("GET", "/v1/inbox?wait=25abc"))
        assertEquals("GET v1/blobs", OfflineTrail.route("GET", "/v1/blobs/0a1b2c?ticket=secret"))
        assertEquals("GET v1/username", OfflineTrail.route("GET", "/v1/username/alice"))
    }

    @Test fun aRequestUnderWayShowsUntilItEnds() {
        val inbox = trail.started("GET v1/inbox wait=0 [signed]")
        val push = trail.started("PUT v1/push [signed]")
        now += 2_500
        trail.ended(push, "200")
        assertEquals("PUT v1/push [signed] → 200 2.5 s", trail.entries().last().text)
        assertEquals(listOf("GET v1/inbox wait=0 [signed] …"), trail.running().map { it.text })
        trail.ended(push, "again")
        assertEquals(1, trail.entries().size)
        trail.ended(inbox, "200")
        assertTrue(trail.running().isEmpty())
    }

    @Test fun savedPast15SecondsReportedOncePast30() {
        val episode = OfflineEpisode(now)
        assertEquals(emptyList<OfflineEpisode.Action>(), episode.tick(5.0) + episode.tick(5.0))
        assertEquals(listOf(OfflineEpisode.Action.SAVE), episode.tick(5.0))
        assertTrue(episode.worthReportingAfterRelaunch)
        assertEquals(listOf(OfflineEpisode.Action.SAVE), episode.tick(5.0))
        assertEquals(listOf(OfflineEpisode.Action.SAVE), episode.tick(5.0))
        assertEquals(listOf(OfflineEpisode.Action.SAVE, OfflineEpisode.Action.REPORT), episode.tick(5.0))
        assertEquals(listOf(OfflineEpisode.Action.SAVE), episode.tick(5.0))
        assertFalse(OfflineEpisode(now, shown = 14.0).worthReportingAfterRelaunch)
        val suspended = OfflineEpisode(now)
        suspended.tick(3600.0)
        assertEquals(OfflineEpisode.TICK_MOST, suspended.shown, 0.0)
    }

    @Test fun savedAndFoundAgainAndTold() {
        trail.note("phase active")
        val running = trail.started("GET v1/inbox wait=0 [signed]")
        now += 2_000
        trail.note("Offline shown")
        val episode = OfflineEpisode(now, 35.0, true, "notification tap", "cellular", "local 0, remote 1", trail.entries(), trail.running())
        val found = OfflineEpisode.decode(episode.encode())
        assertEquals(episode, found)
        assertEquals(listOf("GET v1/inbox wait=0 [signed] …"), found!!.running.map { it.text })
        assertNull(OfflineEpisode.decode("not saved"))
        now += 10_000
        val lines = episode.details("relaunched", now, trail.running()).split('\n')
        assertTrue(lines[0], lines[0].startsWith("relaunched: Offline 35 s on screen since 2027-01-15T08:00:02Z · opened: notification tap"))
        assertTrue(lines[0].contains("network: cellular · local 0, remote 1"))
        assertEquals("  -12.0 s phase active", lines[1])
        assertEquals("  -10.0 s Offline shown", lines[2])
        assertEquals("under way:", lines[3])
        assertEquals("  -12.0 s GET v1/inbox wait=0 [signed] …", lines[4])
        trail.ended(running, "200")
    }

    @Test fun atMostThreeADay() {
        val sent = mutableListOf<Long>()
        assertTrue(OfflineReportLimit.allow(sent, now) && OfflineReportLimit.allow(sent, now + 1) && OfflineReportLimit.allow(sent, now + 2))
        assertFalse(OfflineReportLimit.allow(sent, now + 3))
        assertTrue("a day after the last one, again", OfflineReportLimit.allow(sent, now + 2 + 86_400_000))
        assertEquals("only the last day kept", 1, sent.size)
    }
}
