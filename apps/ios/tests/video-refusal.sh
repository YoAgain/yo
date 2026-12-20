#!/usr/bin/env bash
# A picked or shared video left out (VideoRefusal.swift) on Linux: its words, the core's (stubbed here with the
# core's texts; the core tests them).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
public enum ProductText: Sendable { case videoTooLong, videoUnreadable }
public enum ProductLanguage: Sendable { case english, german }
public func productText(text: ProductText, lang: ProductLanguage) -> String {
  switch text {
  case .videoTooLong: "Video too long"
  case .videoUnreadable: "Can’t Open Video"
  }
}
public func productVideoLimitLabel() -> String { "max 10 s" }
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
cp "$here/VideoRefusal.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$here/../YoApp/Sources/YoApp/Shared/VideoRefusal.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
