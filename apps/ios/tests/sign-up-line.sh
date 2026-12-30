#!/usr/bin/env bash
# No sign-up's spinner stays (SignUpLine.swift) without an iOS device, on Linux or a Mac: a connection that says nothing is
# left for a new one, the name is asked once more, and after the time in all it is over and told once, without the name.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
import Foundation
public struct Header: Sendable {
  public let name: String, value: String
  public init(name: String, value: String) { (self.name, self.value) = (name, value) }
}
public struct HttpResult: Sendable {
  public let status: UInt16, body: Data, error: String?, headers: [Header]
  public init(status: UInt16, body: Data, error: String?, headers: [Header]) {
    (self.status, self.body, self.error, self.headers) = (status, body, error, headers)
  }
}
public protocol HttpTransport: AnyObject, Sendable {
  func request(method: String, path: String, headers: [Header], body: Data) -> HttpResult
  func opened(method: String, path: String, status: UInt16)
}
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
cp "$here/SignUpLine.swift" "$tmp/main.swift"
# The app's own protocol, out of Hub.swift.
{ echo "import Foundation"; echo "import YoCore"
  sed -n '/^protocol TimedTransport/,/^}/p' "$here/../YoApp/Sources/YoApp/Shared/Hub.swift"; } > "$tmp/Timed.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore "$tmp/Timed.swift" \
  "$here/../YoApp/Sources/YoApp/Account/SignUpLine.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
