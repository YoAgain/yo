#!/usr/bin/env bash
# Runs on each benchmark host (or in a local test directory): node.sh OP [ARGS].
# Everything lives under $ROOT: bin/, hub/ (hub.toml, murmur.toml, keys, data, log, pid), load/.
set -euo pipefail
ROOT=${ROOT:?ROOT}
HUB_PORT=${HUB_PORT:-8080}
op=${1:?op}; shift
hub=$ROOT/hub
bin=$ROOT/bin

# A PID counts as ours only if it runs our binary.
ours() { [[ -n ${1:-} && $(readlink "/proc/$1/exe" 2>/dev/null) == "$2" ]]; }
pid_of() { [[ -f $1 ]] && cat "$1" || true; }
cpu_line() { awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat; }
proc_ticks() { # utime+stime of a PID, 0 if gone
    local pid=${1:-}
    if [[ -n $pid && -r /proc/$pid/stat ]]; then awk '{sub(/.*\) /,""); print $12+$13}' "/proc/$pid/stat"; else echo 0; fi
}
wait_http() { # wait until the hub answers or its process dies
    local url=$1 pid=$2
    for _ in $(seq 600); do
        kill -0 "$pid" 2>/dev/null || return 1  # not `ours`: right after the fork it may not have exec'd yo-hub yet
        curl --noproxy '*' -fsS --max-time 1 "$url/" >/dev/null 2>&1 && return 0
        sleep 0.2
    done
    return 1
}

case $op in
serve) # serve bin/ to the run's other hosts while they fetch
    ip=$1 port=$2
    cd "$bin"
    nohup python3 -m http.server --bind "$ip" "$port" </dev/null >"$ROOT/serve.log" 2>&1 &
    echo $! >"$ROOT/serve.pid"
    for _ in $(seq 50); do curl --noproxy '*' -fsS --max-time 1 "http://$ip:$port/SHA256SUMS" >/dev/null 2>&1 && exit 0; sleep 0.1; done
    echo "file server did not start" >&2; exit 1 ;;
unserve)
    pid=$(pid_of "$ROOT/serve.pid")
    if [[ -n $pid ]] && grep -qz 'http.server' "/proc/$pid/cmdline" 2>/dev/null; then kill "$pid"; fi
    rm -f "$ROOT/serve.pid" ;;
fetch) # fetch FROM_URL FILE...: download and check against the served SHA256SUMS
    from=$1; shift
    mkdir -p "$bin"; cd "$bin"
    curl --noproxy '*' -fsS --retry 5 --retry-all-errors -o SHA256SUMS "$from/SHA256SUMS"
    for f in "$@"; do curl --noproxy '*' -fsS --retry 5 --retry-all-errors -o "$f" "$from/$f"; chmod 755 "$f"; done
    grep -E " ($(IFS='|'; echo "$*"))\$" SHA256SUMS | sha256sum -c --quiet - ;;
verify) # verify FILE...: check files put directly
    cd "$bin"; grep -E " ($(IFS='|'; echo "$*"))\$" SHA256SUMS | sha256sum -c --quiet - ;;
start-hub) # start-hub new | start-hub join TOKEN
    pid=$(pid_of "$hub/pid")
    if ours "$pid" "$bin/yo-hub"; then echo "hub already running" >&2; exit 1; fi
    mode=$1
    extra=(YO_MURMUR_NEW_MESH=1)
    [[ $mode == join ]] && extra=("YO_MURMUR_JOIN=$2")
    [[ $mode == restart ]] && extra=()  # a member coming back with its data
    ulimit -n "$(ulimit -Hn)"
    listen=$(sed -n 's/^listen = "\(.*\)"/\1/p' "$hub/hub.toml")
    env -i PATH="$PATH" HOME="$ROOT" "${extra[@]}" RUST_LOG="${RUST_LOG:-warn}" \
        YO_CONFIG="$hub/hub.toml" YO_DB=:memory: \
        YO_BLOB_DIR="$hub/blobs" YO_BLOB_MIN_FREE_MB=0 YO_LIMITS=unlimited \
        YO_HUB_KEY_FILE="$hub/keys/hub.key" YO_SERVER_CERT_FILE="$hub/keys/server.cert" \
        YO_ZK_PARAMS_FILE="$hub/keys/zk.params" YO_OHTTP_KEY_FILE="$hub/keys/ohttp.key" \
        nohup "$bin/yo-hub" </dev/null >>"$hub/log" 2>&1 &
    echo $! >"$hub/pid"
    if ! wait_http "http://$listen" $!; then tail -20 "$hub/log" >&2; exit 1; fi ;;
stop-hub)
    pid=$(pid_of "$hub/pid")
    if ours "$pid" "$bin/yo-hub"; then
        kill "$pid"
        for _ in $(seq 50); do ours "$pid" "$bin/yo-hub" || break; sleep 0.1; done
        if ours "$pid" "$bin/yo-hub"; then
            kill -KILL "$pid"  # a hub busy with a parity backlog may not stop in 5 s; wait until its ports are free
            for _ in $(seq 50); do ours "$pid" "$bin/yo-hub" || break; sleep 0.1; done
        fi
    fi
    rm -f "$hub/pid" ;;
kill9) # crash the hub (chaos): SIGKILL, no shutdown
    pid=$(pid_of "$hub/pid")
    if ours "$pid" "$bin/yo-hub"; then kill -KILL "$pid"; fi
    rm -f "$hub/pid" ;;
files) # evidence before a restart: the data directory and any yo-hub process
    ls -la "$hub/data" 2>&1 || true
    pgrep -a yo-hub || echo "no yo-hub process" ;;
find-yos) # find-yos < tokens: where these Yos are in this hub's stray.db
    python3 "$ROOT/find-yos.py" "$hub/data" ;;
reset-hub) # stop and forget the mesh (keeps configs and keys)
    "$0" stop-hub
    rm -rf "$hub/data" "$hub/blobs" "$hub/log" ;;
running)
    pid=$(pid_of "$hub/pid"); ours "$pid" "$bin/yo-hub" && echo yes || echo no ;;
invite) "$bin/yo-hub" invite --config "$hub/hub.toml" ;;
status) "$bin/yo-hub" status --json --config "$hub/hub.toml" ;;
log) tail -n "${1:-50}" "$hub/log" ;;
window) # window START_MS SECONDS: host and process CPU across the send window, as one JSON line
    start=$1 secs=$2
    now=$(date +%s%3N)
    (( start > now )) && sleep "$(awk -v d=$((start - now)) 'BEGIN{print d/1000}')"
    pid=$(pid_of "$hub/pid"); [[ -n $pid ]] || pid=$(pid_of "$ROOT/load/pid")
    a=$(cpu_line); pa=$(proc_ticks "$pid"); t0=$(date +%s%N)
    sleep "$secs"
    b=$(cpu_line); pb=$(proc_ticks "$pid"); t1=$(date +%s%N)
    python3 - "$a" "$b" "$pa" "$pb" "$t0" "$t1" "$(nproc)" "$(getconf CLK_TCK)" <<'PY'
import json, sys
a, b = ([int(x) for x in s.split()] for s in sys.argv[1:3])
pa, pb, t0, t1, cpus, tck = (int(x) for x in sys.argv[3:])
d = [y - x for x, y in zip(a, b)]  # user nice system idle iowait irq softirq steal
total = sum(d) or 1
print(json.dumps({"host_busy_pct": round(100 * (total - d[3] - d[4]) / total, 1),
                  "steal_pct": round(100 * d[7] / total, 2),
                  "proc_cpu_pct": round(100 * (pb - pa) / tck / ((t1 - t0) / 1e9), 1), "cpus": cpus}))
PY
    ;;
load) # load ARGS...: run rawload, print its JSON line
    mkdir -p "$ROOT/load"
    ulimit -n "$(ulimit -Hn)"
    "$bin/rawload" "$@" >"$ROOT/load/out" 2>"$ROOT/load/err" &
    echo $! >"$ROOT/load/pid"
    if ! wait $!; then tail -5 "$ROOT/load/err" >&2; exit 1; fi
    tail -1 "$ROOT/load/out" ;;
*) echo "unknown op $op" >&2; exit 2 ;;
esac
