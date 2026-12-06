#!/usr/bin/env bash
# dev/strip.sh on a made-up app (macOS, Xcode's tools): every binary stripped, its dSYM matching it and naming its
# functions, the sticker stub untouched, a second run keeps the dSYMs, a binary without all its debug info (none built,
# or one of its object files gone) stops the run unchanged.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
strip_sh=$here/../dev/strip.sh
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# A binary as xtool or Xcode links it: debug info left in the object files, the debug map in the symbol table.
binary() {  # NAME OUT ARCH...
  local name=$1 out=$2 arch objs=()
  shift 2
  printf 'int yo_probe_%s(int x) { return x * 7; }\nint main(int c, char **v) { return yo_probe_%s(c); }\n' "$name" "$name" > "$t/$name.c"
  for arch in "$@"; do
    xcrun clang -g -O0 -arch "$arch" -c "$t/$name.c" -o "$t/$name-$arch.o"
    xcrun clang -arch "$arch" "$t/$name-$arch.o" -o "$t/$name-$arch"
    objs+=("$t/$name-$arch")
  done
  xcrun lipo -create "${objs[@]}" -output "$out"
}
bundle() {  # DIR EXE
  mkdir -p "$1"
  plutil -create xml1 "$1/Info.plist"
  plutil -insert CFBundleExecutable -string "$2" "$1/Info.plist"
}

app=$t/YoApp.app
bundle "$app" YoApp && binary YoApp "$app/YoApp" arm64
bundle "$app/PlugIns/YoNotify.appex" YoNotify && binary YoNotify "$app/PlugIns/YoNotify.appex/YoNotify" arm64
bundle "$app/PlugIns/YoStickers.appex" YoStickers && binary YoStickers "$app/PlugIns/YoStickers.appex/YoStickers" arm64
watch=$app/Watch/YoWatch.app
bundle "$watch" YoWatch && binary YoWatch "$watch/YoWatch" arm64 x86_64   # two slices, as the watch app's
cp "$app/PlugIns/YoStickers.appex/YoStickers" "$t/stub"
probe=$(nm "$app/YoApp" | awk '$3 == "_yo_probe_YoApp" {print $1}')
[ -n "$probe" ] || fail "no _yo_probe_YoApp before stripping"

"$strip_sh" "$t/dsym" "$app"
for bin in "$app/YoApp" "$app/PlugIns/YoNotify.appex/YoNotify" "$watch/YoWatch"; do
  name=$(basename "$bin")
  syms=$(nm -a "$bin")
  [[ "$syms" != *yo_probe* && "$syms" != *" OSO "* ]] || fail "$name still has its symbols"
  [ "$(dwarfdump --uuid "$bin" | awk '{print $2, $3}' | sort)" = \
    "$(dwarfdump --uuid "$t/dsym/$name.dSYM" | awk '{print $2, $3}' | sort)" ] || fail "$name: dSYM UUIDs differ"
  grep -q "$name" "$t/dsym/uuids.txt" || fail "$name not in uuids.txt"
done
[ "$(dwarfdump --uuid "$watch/YoWatch" | wc -l)" -eq 2 ] || fail "watch binary lost a slice"
cmp -s "$t/stub" "$app/PlugIns/YoStickers.appex/YoStickers" || fail "sticker stub changed"
[ ! -e "$t/dsym/YoStickers.dSYM" ] || fail "sticker stub got a dSYM"
# The dSYM names the function the stripped binary no longer does.
[[ "$(atos -arch arm64 -o "$t/dsym/YoApp.dSYM" -l 0x100000000 "0x$probe")" == *yo_probe_YoApp* ]] \
  || fail "the dSYM does not symbolicate _yo_probe_YoApp"

# Again (a step run twice): the dSYMs made before stripping stay, uuids.txt gets no second copy.
before=$(find "$t/dsym" -type f -exec md5 -q {} + | sort | md5 -q)
again=$("$strip_sh" "$t/dsym" "$app")
[[ "$again" == *"already stripped"* ]] || fail "second run did not keep the dSYMs"
[ "$(find "$t/dsym" -type f -exec md5 -q {} + | sort | md5 -q)" = "$before" ] || fail "second run changed the dSYMs"

# No debug info: no dSYM can be made, so the run stops before stripping it.
bare=$t/Bare.app
bundle "$bare" Bare
printf 'int main(void) { return 0; }\n' > "$t/bare.c"
xcrun clang -O1 "$t/bare.c" -o "$bare/Bare"
cp "$bare/Bare" "$t/bare-before"
if "$strip_sh" "$t/dsym2" "$bare" 2>/dev/null; then fail "a binary without debug info was stripped"; fi
cmp -s "$t/bare-before" "$bare/Bare" || fail "a binary without a dSYM was changed"
# Its object file gone (the debug map points at nothing): the same.
gone=$t/Gone.app
bundle "$gone" Gone && binary Gone "$gone/Gone" arm64
rm "$t"/Gone-*.o
cp "$gone/Gone" "$t/gone-before"
if "$strip_sh" "$t/dsym3" "$gone" 2>/dev/null; then fail "a binary whose object file is gone was stripped"; fi
cmp -s "$t/gone-before" "$gone/Gone" || fail "a binary whose object file is gone was changed"
# One of its two object files gone: the dSYM would hold only half, so the same.
half=$t/Half.app
bundle "$half" Half
printf 'int yo_half(int x) { return x + 1; }\n' > "$t/half-a.c"
printf 'int yo_half(int x);\nint main(int c, char **v) { return yo_half(c); }\n' > "$t/half-b.c"
xcrun clang -g -O0 -c "$t/half-a.c" -o "$t/half-a.o"
xcrun clang -g -O0 -c "$t/half-b.c" -o "$t/half-b.o"
xcrun clang "$t/half-a.o" "$t/half-b.o" -o "$half/Half"
rm "$t/half-a.o"
cp "$half/Half" "$t/half-before"
if "$strip_sh" "$t/dsym4" "$half" 2>/dev/null; then fail "a binary missing one object file was stripped"; fi
cmp -s "$t/half-before" "$half/Half" || fail "a binary missing one object file was changed"
echo "strip.sh: ok"
