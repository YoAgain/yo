package app.justyo.android

import uniffi.yo.GroupLeaving
import uniffi.yo.YoException
import uniffi.yo.retryLater

/**
 * How a group is left (as iOS's `LeaveGroup`). [ask] looks who else is in it right now (`YoClient.leavingGroup`),
 * whatever the question said: with someone else they are told first ([tell], the "left" picture), with nobody [leave]
 * comes at once; one left already is done.
 */
internal suspend fun leaveInOrder(ask: suspend () -> GroupLeaving, tell: suspend () -> Unit, leave: suspend () -> Unit) {
    when (ask()) {
        GroupLeaving.OTHERS -> { tell(); leave() }
        GroupLeaving.ALONE -> leave()
        GroupLeaving.GONE -> Unit
    }
}

/**
 * Whether a photo or video to [target] can never go again: nobody else is in the group, or this account is out of it
 * ([left], asked only for a group's refused one). It leaves the queue then, not kept for a tap that cannot send it.
 */
internal fun groupMediaOver(error: Exception, target: String, later: (YoException) -> Boolean = ::retryLater, left: () -> Boolean): Boolean {
    if (error is YoException.GroupEmpty) return true
    return target.startsWith("group:") && error is YoException && !later(error) && left()
}
