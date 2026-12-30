#!/usr/bin/env bash
# When the viewer (HeldMedia.swift) counts a video as seen and lets its time run: from the moment it plays, on Linux with
# the viewer's own load, run and steps, the player and the audio session stood in for (ViewerPlays.swift).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 -I - "$here/../YoApp/Sources/YoApp/List/HeldMedia.swift" "$tmp/viewer.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
start = source.index("  /// Swiped away: the unseen rest goes too")
end = source.index("\n}\n", start)
body = source[start:end].replace("private ", "")
# The photo's own decoding is not for here.
a = body.index("  /// At most 2048 px on the longer side"); b = body.index("  func run() async")
c = body.rfind("\n\n", a, b)
body = body[:a] + body[c + 2:]
Path(sys.argv[2]).write_text("import Foundation\nextension Viewer {\n" + body + "\n}\n")
PY
swiftc -module-cache-path "$tmp/modules" -swift-version 5 "$here/../YoApp/Sources/YoApp/List/ViewerAudio.swift" \
  "$tmp/viewer.swift" -parse-as-library "$here/ViewerPlays.swift" -o "$tmp/check"
"$tmp/check"
