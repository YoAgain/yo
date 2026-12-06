#!/usr/bin/env bash
# Which Yos and notifications another device of the account already showed (ShareBridge.covered, Sync Read, #34), on
# Linux: by thread (a group's without "group:", any case) and sent time, up to and with the mark.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 -I - "$here/../YoApp/Sources/YoApp/Shared/ShareBridge.swift" "$tmp/bridge.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
start = source.index('  /// Whether `marks` cover')
end = source.index('\n}\n', start)
Path(sys.argv[2]).write_text('import Foundation\nstruct SeenThread { let thread: String; let throughMs: UInt64 }\n'
  + 'enum ShareBridge {\n' + source[start:end] + '\n}\n')
PY
cat > "$tmp/main.swift" <<'SWIFT'
func check(_ ok: Bool, _ what: String) { if !ok { fatalError(what) } }
let user = "0a0b0c0d0e0f00112233445566778899"
let group = String(repeating: "ab", count: 32)
let marks = [SeenThread(thread: user, throughMs: 1_700_000_000_200), SeenThread(thread: group, throughMs: 1_700_000_000_500)]
check(ShareBridge.covered(thread: user, id: "\(user)/1700000000100", by: marks), "an older Yo of the thread")
check(ShareBridge.covered(thread: user, id: "\(user)/1700000000200", by: marks), "the Yo shown through")
check(!ShareBridge.covered(thread: user, id: "\(user)/1700000000201", by: marks), "a later one stays")
check(ShareBridge.covered(thread: user.uppercased(), id: "\(user)/1700000000100", by: marks), "any case")
check(ShareBridge.covered(thread: "group:" + group, id: "\(group)/\(user)/1700000000400", by: marks), "a group's")
check(!ShareBridge.covered(thread: "group:" + group, id: "\(group)/\(user)/1700000000600", by: marks), "a later group Yo")
check(!ShareBridge.covered(thread: group, id: "\(group)/\(user)/1700000000400", by: []), "no marks: nothing")
check(!ShareBridge.covered(thread: "ffff", id: "ffff/1700000000100", by: marks), "another thread")
check(!ShareBridge.covered(thread: user, id: nil, by: marks), "no id: never")
check(ShareBridge.covered(thread: user, id: "\(user)/1700000000100/0123456789abcdef0123456789abcdef", by: marks),
  "a media id after the time")
print("Seen marks: by thread and time, through the mark, groups and media ids passed")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/bridge.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
