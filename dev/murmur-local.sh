#!/usr/bin/env bash
# Start N loopback hubs in a fresh directory, or stop/status a previous run.
# dev/murmur-local.sh [start|stop|status] [directory] [count]
set -euo pipefail
umask 077
repo=$(cd "$(dirname "$0")/.." && pwd)
action=start
case ${1:-} in start|stop|status) action=$1; shift ;; esac
dir=$(realpath -m "${1:-/tmp/yo-murm-local}")
count=${2:-4}
bin=${YO_HUB_BIN:-$repo/target/debug/yo-hub}

# Check ownership against both the binary and this run before signalling a PID.
running() {
    [[ $(readlink "/proc/$1/exe" 2>/dev/null) == "$bin" ]] &&
        grep -zFxq "YO_CONFIG=$2" "/proc/$1/environ" 2>/dev/null
}
if [[ $action != start ]]; then
    for file in "$dir"/hub-*/pid; do
        [[ -f $file ]] || continue
        read -r pid < "$file"
        if running "$pid" "${file%/pid}/hub.toml"; then
            if [[ $action == stop ]]; then kill "$pid"; else echo "${file%/pid} running"; fi
        elif [[ $action == status ]]; then
            echo "${file%/pid} stopped"
        fi
    done
    exit 0
fi
[[ $count =~ ^[1-9][0-9]*$ ]] && (( count <= 100 )) || { echo "count must be 1..100" >&2; exit 2; }
mkdir -p "$dir"
if [[ -n $(ls -A "$dir") ]]; then
    echo "start requires an empty directory: $dir" >&2
    exit 1
fi
[[ -n ${YO_HUB_BIN:-} ]] || (cd "$repo" && flock /tmp/claude-1000/yo-build.lock cargo build -p yo-hub) >&2
"$bin" test-keys "$dir/keys"
trap '"$0" stop "$dir"' ERR
urls=()
for (( i=1; i<=count; i++ )); do
    hub=$dir/hub-$i
    mkdir "$hub"
    python3 - "$repo/server/hub/murmur.toml" "$hub" "$i" > "$hub/murmur.toml" <<'PY'
import json, pathlib, sys
template, hub, index = sys.argv[1:]
print(f"""[node]
id = "hub-{index}"
zone = "zone-{index}"
listen = "127.0.0.1:{17400 + int(index)}"
data_dir = {json.dumps(hub + "/data")}
key = "node.key"
""")
print("[cluster]" + pathlib.Path(template).read_text().split("[cluster]", 1)[1])
PY
    invite=()
    if (( i == 1 )); then
        invite+=("YO_MURMUR_NEW_MESH=1")
    else
        prev=$dir/hub-$((i-1))/invite
        invite+=("YO_MURMUR_JOIN=$(<"$prev")")
        rm "$prev"
    fi
    if (( i < count )); then invite+=("YO_MURMUR_INVITE_FILE=$hub/invite"); fi
    url=http://127.0.0.1:$((18000+i))
    cat > "$hub/hub.toml" <<EOF
listen = "${url#http://}"
[mail]
enabled = true
[support]
enabled = true
EOF
    env -i PATH="$PATH" "${invite[@]}" \
        YO_CONFIG="$hub/hub.toml" YO_DB=:memory: \
        YO_BLOB_DIR="$hub/blobs" YO_BLOB_MIN_FREE_MB=0 YO_LIMITS=unlimited \
        YO_HUB_KEY_FILE="$dir/keys/hub.key" YO_SERVER_CERT_FILE="$dir/keys/server.cert" \
        YO_ZK_PARAMS_FILE="$dir/keys/zk.params" YO_OHTTP_KEY_FILE="$dir/keys/ohttp.key" \
        nohup "$bin" </dev/null >"$hub/log" 2>&1 &
    pid=$!
    echo "$pid" > "$hub/pid"
    ready=false
    for (( attempt=0; attempt<300; attempt++ )); do
        kill -0 "$pid" 2>/dev/null || break
        if curl --noproxy '*' -fsS --max-time 1 "$url/" >/dev/null 2>&1; then ready=true; break; fi
        sleep 0.1
    done
    if [[ $ready != true ]]; then tail -20 "$hub/log" >&2; false; fi
    urls+=("$url")
done
(IFS=,; echo "${urls[*]}")
