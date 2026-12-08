#!/usr/bin/env bash
# When the push token goes to the hub (PushResend.swift), on Linux: one the hub has not taken from this client goes,
# also on the app's return once the earlier tries ended; one it took does not go again; no token, nothing.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }
func due(_ token: String?, _ taken: String?, same: Bool = true, running: Int = 0, onReturn: Bool = false) -> Bool {
  PushResend.due(token: token, taken: taken, sameClient: same, running: running, onReturn: onReturn)
}
check(!due(nil, nil), "no token yet: nothing")
check(due("t", nil), "a token the hub never took")
check(due("t2", "t1"), "a new token")
check(!due("t", "t"), "taken from this client: not again")
check(due("t", "t", same: false), "a new client (a new launch, the client opened again): again")
check(due("t", nil, running: 1), "a new token, account or client goes, even while an earlier try waits")
check(due("t", nil, onReturn: true), "the app's return after the tries ended without it: again")
check(!due("t", nil, running: 1, onReturn: true), "the app's return while a try still waits: that one goes on")
check(!due("t", "t", onReturn: true), "the app's return with the token taken: nothing")
print("PushResend: a token the hub has not taken goes again on the app's return, once the tries ended passed")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/../YoApp/Sources/YoApp/App/PushResend.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
