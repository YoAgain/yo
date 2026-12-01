# Shared by up.sh, bench.sh, down.sh and cost.sh. Sourced, not run.
#   DRY_RUN=1        print every aws/ssh/scp command instead of running it (canned answers keep the flow going)
#   YO_CLOUD_LOCAL=1 with DRY_RUN=1: run the host side for real, each "host" a directory and a 127.0.0.x address
# shellcheck shell=bash
set -euo pipefail
CLOUD_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC2034  # used by the scripts that source this
REPO=$(cd "$CLOUD_DIR/../.." && pwd)
YO_CLOUD_HOME=${YO_CLOUD_HOME:-$HOME/.cache/yo-cloud}
BIN_DIR=${BIN_DIR:-$YO_CLOUD_HOME/bin}
TAG=yo-bench
MURMUR_PORT=${MURMUR_PORT:-7400}
HUB_PORT=${HUB_PORT:-8080}
FANOUT_PORT=${FANOUT_PORT:-8099}
DEADMAN_MIN=${DEADMAN_MIN:-120}
DRY_RUN=${DRY_RUN:-0}
YO_CLOUD_LOCAL=${YO_CLOUD_LOCAL:-0}
PROVIDER=${PROVIDER:-lightsail}         # lightsail | hetzner
SSH_USER=ubuntu
REMOTE_ROOT=/home/ubuntu/yo
if [[ $PROVIDER == hetzner ]]; then SSH_USER=root; REMOTE_ROOT=/root/yo; fi
if [[ $YO_CLOUD_LOCAL == 1 && $DRY_RUN != 1 ]]; then
    echo "YO_CLOUD_LOCAL=1 needs DRY_RUN=1 (aws is never called in a local test)" >&2; exit 2
fi

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
loud() {
    local line='!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!'
    printf '\n%s\n!!! %s\n%s\n\n' "$line" "$*" "$line" >&2
}
need() { for c in "$@"; do command -v "$c" >/dev/null || die "missing tool: $c"; done; }
need jq python3 curl
if [[ $PROVIDER == hetzner ]]; then [[ $DRY_RUN == 1 ]] || need ssh scp
else [[ $DRY_RUN == 1 ]] || need aws ssh scp; fi

# --- hetzner ---------------------------------------------------------------------------------------------------
# hc METHOD PATH [curl args]: one Hetzner Cloud API call. The token is read from HCLOUD_TOKEN_FILE and handed to
# curl as a header file on a pipe: it never appears in argv, logs or run state.
HCLOUD_TOKEN_FILE=${HCLOUD_TOKEN_FILE:-$HOME/.config/yo-cloud/hcloud-token}
hc() {
    local m=$1 p=$2; shift 2
    if [[ $DRY_RUN == 1 ]]; then echo "+ hcloud $m $p" >&2; echo '{}'; return; fi
    curl -sS --max-time 60 -X "$m" -H 'Content-Type: application/json' \
        -H @<(printf 'Authorization: Bearer %s\n' "$(tr -d ' \n' <"$HCLOUD_TOKEN_FILE")") \
        "https://api.hetzner.cloud/v1$p" "$@"
}
# hc_all KIND [selector]: every resource of a kind (servers, ssh_keys, firewalls, primary_ips), all pages.
hc_all() {
    local kind=$1 sel=${2:-} page=1 out
    while :; do
        out=$(hc GET "/$kind?per_page=50&page=$page${sel:+&label_selector=$sel}")
        jq -c --arg k "$kind" '.[$k][]?' <<<"$out"
        [[ $(jq -r '.meta.pagination.next_page // empty' <<<"$out") ]] || break
        page=$((page + 1))
    done
}

# --- aws -------------------------------------------------------------------------------------------------------
# Every AWS call goes through here. In DRY_RUN it is printed and answered from the planned state.
aws_ls() {
    if [[ $DRY_RUN == 1 ]]; then
        local line; line=$(printf ' %q' "$@"); echo "+ aws lightsail --region $REGION$line" >&2
        fake_aws "$@"
    else
        aws lightsail --region "$REGION" --output json "$@"
    fi
}

fake_aws() {
    local cmd=$1
    case $cmd in
    get-regions) echo '{"regions":[{"name":"eu-north-1"},{"name":"us-east-1"}]}' ;;
    get-bundles) cat <<'JSON'
{"bundles":[
 {"bundleId":"nano_3_0","price":5.0,"cpuCount":2,"ramSizeInGb":0.5,"isActive":true,"supportedPlatforms":["LINUX_UNIX"]},
 {"bundleId":"micro_3_0","price":7.0,"cpuCount":2,"ramSizeInGb":1.0,"isActive":true,"supportedPlatforms":["LINUX_UNIX"]},
 {"bundleId":"small_3_0","price":12.0,"cpuCount":2,"ramSizeInGb":2.0,"isActive":true,"supportedPlatforms":["LINUX_UNIX"]},
 {"bundleId":"small_ipv6_3_0","price":10.0,"cpuCount":2,"ramSizeInGb":2.0,"isActive":true,"supportedPlatforms":["LINUX_UNIX"]},
 {"bundleId":"small_win_3_0","price":20.0,"cpuCount":2,"ramSizeInGb":2.0,"isActive":true,"supportedPlatforms":["WINDOWS"]},
 {"bundleId":"medium_3_0","price":24.0,"cpuCount":2,"ramSizeInGb":4.0,"isActive":true,"supportedPlatforms":["LINUX_UNIX"]}]}
JSON
    ;;
    get-instances)
        # Planned hosts appear running with documentation addresses (or loopback addresses in a local test).
        local file=${STATE:-/nonexistent}/plan.tsv
        if [[ ! -f $file || -f $STATE/deleted ]]; then echo '{"instances":[]}'; return; fi
        python3 - "$file" "$RUN" "$YO_CLOUD_LOCAL" <<'PY'
import json, sys
plan, run, local = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
out = []
for line in open(plan):
    name, role, i = line.split()
    i = int(i)
    host = 10 + i if role == "hub" else 200 + i
    pub = f"127.0.0.{host}" if local else f"203.0.113.{host}"
    priv = f"127.0.0.{host}" if local else f"172.26.0.{host}"
    out.append({"name": name, "state": {"name": "running"}, "publicIpAddress": pub, "privateIpAddress": priv,
                "tags": [{"key": "yo-bench", "value": run}, {"key": "yo-role", "value": role}]})
print(json.dumps({"instances": out}))
PY
        ;;
    get-key-pairs)
        if [[ -n ${STATE:-} && -f $STATE/key.pub && ! -f $STATE/deleted ]]; then
            jq -n --arg n "$TAG-$RUN" --arg r "$RUN" '{keyPairs:[{name:$n,tags:[{key:"yo-bench",value:$r}]}]}'
        else echo '{"keyPairs":[]}'; fi ;;
    get-instance-metric-data)
        local metric
        metric=$(sed -n 's/.*--metric-name \([^ ]*\).*/\1/p' <<<"$*")
        if [[ $metric == BurstCapacityPercentage ]]; then
            echo '{"metricData":[{"minimum":97.0,"average":98.0,"maximum":100.0,"timestamp":"2026-01-01T00:00:00Z"}]}'
        else
            echo '{"metricData":[{"minimum":40.0,"average":55.0,"maximum":71.0,"timestamp":"2026-01-01T00:00:00Z"}]}'
        fi ;;
    delete-instance) [[ -n ${STATE:-} ]] && touch "$STATE/deleted"; echo '{"operations":[]}' ;;
    *) echo '{"operations":[]}' ;;
    esac
}

# Cheapest active Linux bundle with 2 vCPU and 2 GB and a public IPv4 address (not an _ipv6 bundle).
default_bundle() {
    aws_ls get-bundles | jq -r '
        [.bundles[] | select(.isActive and (.supportedPlatforms | index("LINUX_UNIX")) and .cpuCount == 2
          and .ramSizeInGb == 2 and (.bundleId | test("ipv6") | not))] | sort_by(.price) | first | .bundleId // empty'
}

# --- run state -------------------------------------------------------------------------------------------------
# $YO_CLOUD_HOME/<run>/: run.env, plan.tsv (name role index), hosts.tsv (name role index public private), key,
# known_hosts, logs/, results.*. Nothing secret leaves this directory; it is in no repository.
load_run() {
    RUN=${1:?run id}
    STATE=$YO_CLOUD_HOME/$RUN
    [[ -f $STATE/run.env ]] || die "no run $RUN in $YO_CLOUD_HOME"
    # shellcheck source=/dev/null
    source "$STATE/run.env"
    if [[ ${PROVIDER:-} == hetzner ]]; then SSH_USER=root; REMOTE_ROOT=/root/yo; fi
    export DRY_RUN YO_CLOUD_LOCAL
}

hosts() { awk -v r="${1:-}" 'r == "" || $2 == r' "$STATE/hosts.tsv"; }
host_field() { awk -v n="$1" -v f="$2" '$1 == n {print $f}' "$STATE/hosts.tsv"; }
hub_name() { printf '%s-%s-hub-%02d' "$TAG" "$RUN" "$1"; }
load_name() { printf '%s-%s-load-%02d' "$TAG" "$RUN" "$1"; }
priv_of() { host_field "$1" 5; }
root_of() { if [[ $YO_CLOUD_LOCAL == 1 ]]; then echo "$STATE/local/$1"; else echo "$REMOTE_ROOT"; fi; }

ssh_opts() {
    [[ -f $STATE/ssh_config ]] && echo -F "$STATE/ssh_config"
    echo -i "$STATE/key" -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR \
        -o UserKnownHostsFile="$STATE/known_hosts" -o StrictHostKeyChecking=accept-new \
        -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 \
        -o ControlMaster=auto -o ControlPath="$STATE/cm-%C" -o ControlPersist=20m
}

# on_host HOST OP [ARGS]: run dev/cloud/node.sh OP on a host.
on_host() {
    local name=$1; shift
    local root; root=$(root_of "$name")
    if [[ $YO_CLOUD_LOCAL == 1 ]]; then
        ROOT=$root HUB_PORT=$HUB_PORT bash "$root/node.sh" "$@"
    elif [[ $DRY_RUN == 1 ]]; then
        local line; line=$(printf ' %q' "$@")
        echo "+ ssh $SSH_USER@$(host_field "$name" 4) ROOT=$root bash $root/node.sh$line" >&2
        fake_node "$name" "$@"
    else
        local q; q=$(printf ' %q' "$@")
        # shellcheck disable=SC2046,SC2029
        ssh $(ssh_opts) "$SSH_USER@$(host_field "$name" 4)" "ROOT=$root HUB_PORT=$HUB_PORT bash $root/node.sh$q"
    fi
}

# Canned host answers for a printed dry run.
fake_node() {
    local name=$1 op=$2
    case $op in
    invite) echo "dry-invite-for-$name" ;;
    running) echo yes ;;
    status)
        local n; n=$(cat "$STATE/members" 2>/dev/null || echo 1)
        python3 -c 'import json,sys; n=int(sys.argv[1]); print(json.dumps({"id":"hub-1","role":"leader","lag":0,
"members":[{"id":f"hub-{i}","zone":f"zone-{i}","reachable":True} for i in range(1,n+1)],"pending_parity_copies":0}))' "$n" ;;
    window) echo '{"host_busy_pct": 50.0, "steal_pct": 0.1, "proc_cpu_pct": 95.0, "cpus": 2}' ;;
    load)
        python3 - "$@" <<'PY'
import json, sys
args = sys.argv[3:]
secs = int(args[args.index("--seconds") + 1]); conns = int(args[args.index("--connections") + 1])
print(json.dumps({"ok": 500 * conns * secs, "errors": 0, "statuses": {}, "seconds": secs, "late_ms": 0, "conns": conns,
                  "per_second": [500 * conns] * secs, "hist_base": 1.05, "hist": {"150": 100, "160": 5}}))
PY
        ;;
    esac
}

# put HOST LOCAL_FILE REL_PATH: copy a file to ROOT/REL_PATH on a host.
put() {
    local name=$1 src=$2 rel=$3 root; root=$(root_of "$name")
    if [[ $YO_CLOUD_LOCAL == 1 ]]; then
        mkdir -p "$(dirname "$root/$rel")"; cp "$src" "$root/$rel"
    elif [[ $DRY_RUN == 1 ]]; then
        echo "+ scp $src $SSH_USER@$(host_field "$name" 4):$root/$rel" >&2
    else
        # shellcheck disable=SC2046,SC2029
        ssh $(ssh_opts) "$SSH_USER@$(host_field "$name" 4)" "mkdir -p $(dirname "$root/$rel")"
        # shellcheck disable=SC2046
        scp -q $(ssh_opts) "$src" "$SSH_USER@$(host_field "$name" 4):$root/$rel"
    fi
}

# each CMD -- ARG...: run CMD ARG for every ARG, at most $PAR at once; fails if any failed.
each() {
    local cmd=() fail=0 pids=() a
    while [[ $1 != -- ]]; do cmd+=("$1"); shift; done; shift
    for a in "$@"; do
        "${cmd[@]}" "$a" &
        pids+=($!)
        if (( ${#pids[@]} >= ${PAR:-8} )); then wait "${pids[0]}" || fail=1; pids=("${pids[@]:1}"); fi
    done
    for a in "${pids[@]}"; do wait "$a" || fail=1; done
    return $fail
}

remind() {
    if [[ $YO_CLOUD_LOCAL == 1 ]]; then loud "Local test run $RUN: stop its processes with $CLOUD_DIR/down.sh $RUN"; return; fi
    loud "Run $RUN is billing until: $CLOUD_DIR/down.sh $RUN   (shutdown -h stops CPUs after ${DEADMAN_MIN} min; stopped instances STILL BILL)"; }

# --- mesh ------------------------------------------------------------------------------------------------------
JOIN_PARALLEL=${JOIN_PARALLEL:-4}

members() { on_host "$(hub_name 1)" status | jq -r '[.members[] | select(.reachable)] | length'; }

# wait_members N: until hub-1 sees N reachable members (and, with SETTLED=1, no sync lag).
wait_members() {
    local want=$1 got=0 status
    if [[ $DRY_RUN == 1 && $YO_CLOUD_LOCAL != 1 ]]; then echo "$want" >"$STATE/members"; return 0; fi
    for _ in $(seq "${MEMBER_WAIT:-120}"); do
        status=$(on_host "$(hub_name 1)" status 2>/dev/null) || status='{}'
        got=$(jq -r '[.members[]? | select(.reachable)] | length' <<<"$status")
        if (( got == want )) && { [[ ${SETTLED:-0} != 1 ]] || [[ $(jq -r '.lag // 1' <<<"$status") == 0 ]]; }; then
            return 0
        fi
        sleep 1
    done
    die "mesh has $got reachable members, want $want"
}

start_joined() { # start_joined INDEX TOKEN
    on_host "$(hub_name "$1")" start-hub join "$2" || { on_host "$(hub_name "$1")" log 30 >&2 || true; return 1; }
}

# grow_mesh FROM TO: hub FROM..TO join through invites from hub-1, JOIN_PARALLEL at a time.
grow_mesh() {
    local from=$1 to=$2 i j
    for (( i=from; i<=to; i+=JOIN_PARALLEL )); do
        local batch=() pids=() fail=0
        for (( j=i; j<=to && j<i+JOIN_PARALLEL; j++ )); do
            local token; token=$(on_host "$(hub_name 1)" invite) || die "hub-1 gave no invite"
            batch+=("$j" "$token")
        done
        log "joining hubs $i..$((i + ${#batch[@]} / 2 - 1))"
        for (( j=0; j<${#batch[@]}; j+=2 )); do start_joined "${batch[j]}" "${batch[j+1]}" & pids+=($!); done
        for j in "${pids[@]}"; do wait "$j" || fail=1; done
        (( fail == 0 )) || die "a join failed"
        wait_members "$(( i + ${#batch[@]} / 2 - 1 ))"
    done
}

found_mesh() { # hub-1 founds a new mesh
    on_host "$(hub_name 1)" start-hub new || { on_host "$(hub_name 1)" log 30 >&2 || true; die "hub-1 did not start"; }
    wait_members 1
}
