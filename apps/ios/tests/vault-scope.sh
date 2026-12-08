#!/usr/bin/env bash
# Every app that makes a client pins the vault scope (setVaultScope: the hub's host and the app `yo`, Oy spec 2.6)
# where it picks the hub (useHub), before any client is made. Without it the core has no vault: the keychain door and a
# link into an account with a vault end in YoError.State (the standalone watch, #31). Linux or a Mac, sources only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here/../../.." <<'EOF'
import pathlib, re, sys

root = pathlib.Path(sys.argv[1]).resolve()
apps = root / "apps"
makes = re.compile(r"YoClient\.(openDb|register\w*|restore\w*)\s*\(|\blinkStart\s*\(")

def sources(*dirs):
    for d in dirs:
        yield from (p for p in (root / d).rglob("*") if p.suffix in (".swift", ".kt"))

# The Wear app compiles some of the phone app's files as they are (wear/build.gradle.kts, phoneFiles).
gradle = (apps / "android/wear/build.gradle.kts").read_text()
phone_files = re.search(r'val phoneFiles = listOf\(([^)]*)\)', gradle)
assert phone_files, "wear/build.gradle.kts: phoneFiles not found"
wear_shared = [apps / "android/app/src/main/java/app/justyo/android" / name
               for name in re.findall(r'"([^"]+)"', phone_files.group(1))]

targets = {
    "iOS app": list(sources("apps/ios/YoApp/Sources")),
    "watch (standalone)": list(sources("apps/ios/YoWatch/Sources/Standalone", "apps/ios/YoWatch/Sources/Shared")),
    "Android app": list(sources("apps/android/app/src/main")),
    "Wear OS": list(sources("apps/android/wear/src/main")) + wear_shared,
}

failures = []
covered = set()
for name, files in targets.items():
    covered.update(files)
    texts = {f: f.read_text() for f in files}
    if not any(makes.search(t) for t in texts.values()):
        failures.append(f"{name}: makes no client any more (update this check)")
        continue
    # useHub, then setVaultScope with the app "yo", in the same place.
    pinned = [f for f, t in texts.items()
              if "useHub(" in t and re.search(r'setVaultScope\(.*"yo"', t)
              and t.index("useHub(") < re.search(r"setVaultScope\(", t).start()]
    if not pinned:
        failures.append(f"{name}: useHub without setVaultScope(…, \"yo\") after it")
        continue
    # Kotlin keeps it in Hub.init: the app must call that.
    if any(f.suffix == ".kt" for f in pinned):
        callers = [f for f, t in texts.items() if re.search(r"\bHub\.init\(", t)]
        if not callers:
            failures.append(f"{name}: Hub.init (the vault scope) never called")

# A new app making clients must be listed here.
for f in apps.rglob("*"):
    if f.suffix in (".swift", ".kt") and "/test" not in str(f.relative_to(apps)).lower() and f not in covered:
        if makes.search(f.read_text()):
            failures.append(f"{f.relative_to(root)} makes a client in no target of this check")

for line in failures:
    print("vault-scope:", line)
if failures:
    sys.exit(1)
print("vault-scope: ok,", ", ".join(targets))
EOF
