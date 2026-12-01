#!/usr/bin/env bash
# Build yo-hub and rawload for the Lightsail Ubuntu 24.04 blueprint (glibc 2.39) in an ubuntu:24.04 container,
# then check both start there. Output: ~/.cache/yo-cloud/bin/{yo-hub,rawload,SHA256SUMS}.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
murmur=${MURMUR_DIR:-$(realpath "$repo/../../Murmuration")}
# MURMUR_SRC: build from another checkout (e.g. a clean worktree of HEAD), mounted at the path the hub expects.
murmur_src=${MURMUR_SRC:-$murmur}
# YO_SRC: a copy of this repository mounted in its place (LOCKED=0 may then update that copy's Cargo.lock).
yo_src=${YO_SRC:-$repo}
locked=--locked; [[ ${LOCKED:-1} == 1 ]] || locked=
bench=${BENCH_DIR:-/tmp/claude-1000/scale2/bench}
cache=$HOME/.cache/yo-cloud
out=${OUT_DIR:-$cache/bin}
rust=$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$repo/rust-toolchain.toml")
image=yo-cloud-build:$rust
mkdir -p "$cache/target" "$HOME/.cache/yo-cargo" "$out"
docker image inspect "$image" >/dev/null 2>&1 ||
    docker build -q --build-arg RUST="$rust" -t "$image" -f "$here/Dockerfile.build" "$here" >/dev/null
# Paths are mounted at their host paths: the hub's Murmur and rawload's yo deps are path dependencies.
run() {
    flock /tmp/claude-1000/yo-build.lock systemd-run --user --scope -q -p MemoryMax=8G \
        env CARGO_BUILD_JOBS=8 docker run --rm --network host --memory 8g --cpus 8 \
        -e CARGO_HOME=/cargo -e CARGO_BUILD_JOBS=8 -e CARGO_TERM_COLOR=never -e CARGO_TARGET_DIR=/target \
        -v "$HOME/.cache/yo-cargo:/cargo" -v "$cache/target:/target" \
        -v "$yo_src:$repo" -v "$murmur_src:$murmur" -v "$bench:$bench" -w "$repo" "$image" "$@"
}
run cargo build --release $locked -p yo-hub
run cargo build --release --manifest-path "$bench/rawload/Cargo.toml"
run cargo build --release $locked -p yo-tests --bin yo-chaos
install -m 755 "$cache/target/release/yo-hub" "$cache/target/release/rawload" "$cache/target/release/yo-chaos" "$out/"
(cd "$out" && sha256sum yo-hub rawload yo-chaos > SHA256SUMS)
# Start check on the target userland.
docker run --rm -v "$out:/b:ro" ubuntu:24.04 sh -c '
    ldd --version | head -1
    /b/yo-hub test-keys /tmp/k && test -s /tmp/k/hub.key || exit 1
    /b/yo-hub status --json 2>&1 | grep -q "missing Murmur config" || exit 1
    /b/rawload --bogus x 2>&1 | grep -q "flag --bogus" || exit 1
    /b/yo-chaos --bogus 1 >/dev/null 2>&1; [ $? -lt 126 ] || exit 1
    echo "yo-hub, rawload and yo-chaos start on ubuntu:24.04"'
cat "$out/SHA256SUMS"
