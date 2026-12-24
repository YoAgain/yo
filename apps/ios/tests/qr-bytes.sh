#!/usr/bin/env bash
# The bytes read out of a scanned safety number's QR code (Account/QRBytes.swift), on Linux.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -parse-as-library \
  "$here/QRBytesTest.swift" "$here/../YoApp/Sources/YoApp/Account/QRBytes.swift" -o "$tmp/check"
"$tmp/check"
