#!/usr/bin/env bash
# A sign-in's step under a system alert, left for the background and back, on Linux: the app's own SignInStep.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/YoCore.swift" <<'SWIFT'
public enum YoError: Error { case Network(message: String), Save(message: String), Refused(status: UInt16), State, Closed }
SWIFT
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -emit-library -emit-module -module-name YoCore "$tmp/YoCore.swift" -o "$tmp/libYoCore.so"
cp "$here/SignInStep.swift" "$tmp/main.swift"
swiftc -module-cache-path "$tmp/modules" -swift-version 6 -I "$tmp" -L "$tmp" -lYoCore \
  "$here/../YoApp/Sources/YoApp/Shared/SharedAccess.swift" "$here/../YoApp/Sources/YoApp/Shared/AppExits.swift" \
  "$here/../YoApp/Sources/YoApp/Account/SignInStep.swift" "$tmp/main.swift" -o "$tmp/check"
LD_LIBRARY_PATH="$tmp${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$tmp/check"
