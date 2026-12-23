#!/usr/bin/env bash
# What the status dot and the contacts' list read of every contact (Account/ContactState.swift), on Linux: nothing goes
# to the hub for it; only a contact's own page looks that one up, for its safety number.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
app="$here/../YoApp/Sources/YoApp"
tmp=$(mktemp -d)
trap "rm -rf \"$tmp\"" EXIT
sed "s/^import YoCore$//" "$app/Account/ContactState.swift" > "$tmp/ContactState.swift"
cp "$here/ContactState.swift" "$tmp/Check.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 "$tmp/Check.swift" "$tmp/ContactState.swift" \
  -parse-as-library -o "$tmp/check"
"$tmp/check"
