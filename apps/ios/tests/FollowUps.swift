// The time the notification service's requests get after the inbox's answer (FollowUps.swift).
let time = FollowUps(budget: 6)
precondition(time.timeout(10, at: 100) == 6)
time.inboxAnswered(at: 100)
precondition(time.timeout(10, at: 100) == 6)
precondition(time.timeout(10, at: 104) == 2)
precondition(time.timeout(1.5, at: 100) == 1.5)
// Never none: a request that fails at once told nothing of the line.
precondition(time.timeout(10, at: 105.5) == 1)
precondition(time.timeout(10, at: 130) == 1)
// The next page's have their own.
time.inboxAnswered(at: 130)
precondition(time.timeout(10, at: 131) == 5)
print("follow-ups end in time")
