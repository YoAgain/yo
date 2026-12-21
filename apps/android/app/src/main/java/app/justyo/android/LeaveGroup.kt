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
 * "Group Is Empty" for [group], a Yo, photo or video to it having found nobody else in it. Never for one of [leaving]:
 * its "LEO left" finds the same, and the answer was given already.
 */
internal fun AppState.foundEmpty(group: Friend, leaving: Set<String>) =
    if (group.target in leaving) this else copy(emptyGroup = group)

/** This account is out of [targets], here or by another device: nothing to ask about them. */
internal fun AppState.withoutLeft(targets: Set<String>) =
    if (emptyGroup?.target in targets) copy(emptyGroup = null) else this

/**
 * Whether a photo or video to [target] can never go again: nobody else is in the group, or this account is out of it
 * ([left], asked only for a group's refused one). It leaves the queue then, not kept for a tap that cannot send it.
 */
internal fun groupMediaOver(error: Exception, target: String, later: (YoException) -> Boolean = ::retryLater, left: () -> Boolean): Boolean {
    if (error is YoException.GroupEmpty) return true
    return target.startsWith("group:") && error is YoException && !later(error) && left()
}
