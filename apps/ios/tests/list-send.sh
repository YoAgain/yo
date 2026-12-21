#!/usr/bin/env bash
# A Yo from the list (Inbox.sendNow, the shipped lines), on Linux: one that waits in the outbox is never "Not Sent",
# to a group as to a friend, so nobody taps a second one.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap "rm -rf \"$tmp\"" EXIT
{
  echo "import Foundation"
  echo "extension Inbox {"
  sed -n "/^  private func sendNow(/,/^  \/\/\/ Yos that met /p" "$app/List/Inbox.swift" | sed "s/^  private func sendNow/  func sendNow/"
  echo "}"
} > "$tmp/SendNow.swift"
grep -q "func sendNow" "$tmp/SendNow.swift"
sed "s/^import YoCore$//" "$app/Shared/Waits.swift" > "$tmp/Waits.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$here/ListSend.swift" "$tmp/SendNow.swift" "$tmp/Waits.swift" \
  -parse-as-library -o "$tmp/check"
"$tmp/check"
