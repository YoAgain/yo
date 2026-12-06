#!/usr/bin/env bash
# Strips the symbol tables of the shipped binaries (TestFlight): the app, its extensions and the watch app with its
# widgets, about 20 MB of the installed app. Each binary's dSYM is made first, from the symbol table's debug map
# (strip removes it), and kept in DSYM_DIR with the binary's UUID in DSYM_DIR/uuids.txt: crash frames are symbolicated
# with these (AGENTS.md, iOS). Plain strip, as Xcode strips an app's executables (STRIP_STYLE all). Development builds
# (dev/push.sh, dev/sim.sh) keep their symbols.
#   dev/strip.sh DSYM_DIR BUNDLE...    each .app or .appex and those inside it (PlugIns/*.appex, Watch/*.app)
# Before signing: a stripped binary's signature no longer matches. Run twice, a binary keeps the dSYM made first.
set -euo pipefail
dsyms=${1:?usage: strip.sh DSYM_DIR BUNDLE...}
shift
[ $# -gt 0 ] || { echo "usage: strip.sh DSYM_DIR BUNDLE..." >&2; exit 2; }
mkdir -p "$dsyms"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

uuids() { xcrun dwarfdump --uuid "$1" | awk '/^UUID:/ {print $2, $3}' | sort; }
# A dSYM for BIN: the same UUIDs, and debug info in every slice (dsymutil writes one without when the debug map is
# empty or its object files are gone, and says so only as a warning).
complete() {
  local dwarf archs arch
  [ "$(uuids "$1")" = "$(uuids "$2")" ] || return 1
  dwarf=$1/Contents/Resources/DWARF/$(basename "$2")
  archs=$(xcrun lipo -archs "$dwarf") && [ -n "$archs" ] || return 1
  for arch in $archs; do
    [[ "$(xcrun size -m -arch "$arch" "$dwarf")" == *"__debug_info: "[1-9]* ]] || return 1
  done
}

strip_one() {
  local exe bin dsym before
  exe=$(python3 -I -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["CFBundleExecutable"])' "$1/Info.plist")
  bin=$1/$exe
  # The sticker pack's executable is Apple's stub, compared with its copy beside Payload/ (dev/stickers.sh).
  [ "$exe" != YoStickers ] || return 0
  dsym=$dsyms/$exe.dSYM
  if [ -d "$dsym" ] && complete "$dsym" "$bin"; then
    echo "strip.sh: $exe already stripped, its dSYM kept"
  else
    xcrun dsymutil "$bin" -o "$work/$exe.dSYM" 2> "$work/dsymutil.txt" || { cat "$work/dsymutil.txt" >&2; exit 1; }
    cat "$work/dsymutil.txt" >&2
    # No debug info to keep (built without it, stripped already), or only part of it (an object file it could not
    # read, which dsymutil only warns about): nothing is stripped.
    if grep -qiE 'unable to open|timestamp mismatch|no debug symbols' "$work/dsymutil.txt" \
      || ! complete "$work/$exe.dSYM" "$bin"; then
      echo "strip.sh: no complete dSYM for $bin" >&2
      exit 1
    fi
    rm -rf "$dsym"
    mv "$work/$exe.dSYM" "$dsym"
    xcrun dwarfdump --uuid "$bin" >> "$dsyms/uuids.txt"
  fi
  before=$(wc -c < "$bin")
  xcrun strip "$bin"
  echo "strip.sh: $exe $((before / 1024)) KB -> $(( $(wc -c < "$bin") / 1024 )) KB"
}

walk() {
  local inner
  strip_one "${1%/}"
  for inner in "${1%/}"/PlugIns/*.appex "${1%/}"/Watch/*.app; do
    if [ -d "$inner" ]; then walk "$inner"; fi
  done
}

for bundle in "$@"; do
  [ -f "$bundle/Info.plist" ] || { echo "strip.sh: no bundle at $bundle" >&2; exit 1; }
  walk "$bundle"
done
