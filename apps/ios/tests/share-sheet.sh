#!/usr/bin/env bash
# The share sheet's own model (ShareModel in ShareViewController.swift) on Linux, the other app and iOS stood in for by
# ShareSheet.swift: several photos of which some hang in iCloud, a friend tapped and the sheet closed. What came is with
# the app once, in its order; what did not is told by the next start of Yo; and it is over within a moment.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source="$here/../YoApp/Sources"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '/^final class ShareModel/ { on = 1; print "@MainActor" } /^final class Stop/ { on = 1 } on; /^}/ { on = 0 }' \
  "$source/Extensions/YoShare/ShareViewController.swift" > "$tmp/model"
grep -q "func cancel()" "$tmp/model" || { echo "ShareViewController.swift: ShareModel not found"; exit 1; }
cat "$here/ShareSheet.swift" "$tmp/model" > "$tmp/Model.swift"
cat > "$tmp/main.swift" <<'SWIFT'
await checkAll()
print("Share sheet: hanging photos hold up nothing, each that came is there once, what did not come is told passed")
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$here/WaitsCore.swift" -o "$tmp/libYoCore.so"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$source/YoApp/Shared/Waits.swift" "$source/YoApp/Shared/ShareNote.swift" "$source/YoApp/Shared/PickFetch.swift" \
  "$source/Extensions/YoShare/ShareSend.swift" "$source/Extensions/YoShare/ShareRest.swift" "$tmp/Model.swift" "$tmp/main.swift" -o "$tmp/check"
TMPDIR="$tmp" LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" timeout 120 "$tmp/check"
