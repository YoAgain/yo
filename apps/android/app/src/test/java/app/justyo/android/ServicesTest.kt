package app.justyo.android

import org.junit.Assert.*
import org.junit.Test
import uniffi.yo.YoConnection

/** Settings › Devices › Services: what the section shows of the core's connections. */
class ServicesTest {
    private fun connection(connected: Boolean = false, waiting: Boolean = false, refused: Boolean = false, ending: Boolean = false) =
        YoConnection("ab12", "IFTTT", connected, waiting, refused, ending)

    @Test fun connectedWithItsTime() {
        val shown = connectedService(connection(connected = true), 1_765_000_000_000uL)!!
        assertEquals(ConnectedService("ab12", "IFTTT", ConnectedService.Phase.CONNECTED, 1_765_000_000_000L), shown)
        assertNull("not said: no date", connectedService(connection(connected = true), 0uL)!!.sinceMs)
    }

    @Test fun connectIsOnFromYo11() {
        assertTrue("Yo 1.1: a connect link asks (which services there are is the hub's)", SERVICES_CONNECT)
    }

    @Test fun onTheWayInOrOutHasNoDateAndRefusedOrEndedIsNotShown() {
        assertEquals(ConnectedService.Phase.CONNECTING, connectedService(connection(waiting = true), 5uL)!!.phase)
        assertNull(connectedService(connection(waiting = true), 5uL)!!.sinceMs)
        assertEquals(ConnectedService.Phase.DISCONNECTING, connectedService(connection(ending = true), 0uL)!!.phase)
        assertNull(connectedService(connection(refused = true), 0uL))
        assertNull(connectedService(connection(), 0uL))
    }
}
