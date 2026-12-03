#!/bin/sh
# Work across Yo and Oy: points the Oy crates at a sibling checkout instead of the tag in Cargo.toml.
#
#   dev/oy-local.sh on      writes .cargo/oy-local.toml (ignored; .cargo/config.toml includes it)
#   dev/oy-local.sh off     removes it
#
# The checkout is ../oy, or $OY_DIR (absolute, or relative to this repository).
# While on, cargo rewrites Cargo.lock: build without --locked, and run `off` and restore Cargo.lock before a commit
# (dev/check-deps.py, run by CI, refuses a lock without Oy's tagged commit).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
file=$root/.cargo/oy-local.toml
case "${1:-}" in
  on)
    oy=${OY_DIR:-../oy}
    for crate in protocol client server; do
      [ -f "$(cd "$root" && cd "$oy" && pwd)/$crate/Cargo.toml" ] || { echo "no Oy checkout at $oy" >&2; exit 1; }
    done
    cat >"$file" <<EOF
# Written by dev/oy-local.sh; \`dev/oy-local.sh off\` removes it.
[patch."https://github.com/chriopter/Oy"]
oyip = { path = "$oy/protocol" }
oy-client = { path = "$oy/client" }
oy-hub = { path = "$oy/server" }
EOF
    echo "Oy from $oy" ;;
  off)
    rm -f "$file"
    echo "Oy from its tag (Cargo.toml); restore Cargo.lock if it changed: git checkout Cargo.lock core/tests/fuzz/Cargo.lock" ;;
  *)
    echo "usage: dev/oy-local.sh on|off" >&2
    exit 2 ;;
esac
