#!/usr/bin/env bash
# bench.sh RUN [SIZES]: scaling steps on a run from up.sh. Results: ~/.cache/yo-cloud/RUN/results.{md,jsonl}.
#
# The mesh is founded again on hub-1 and grows by joins to each step's size (1,2,4,...): every step measures a
# mesh of exactly k members, all under load. Loading only k hubs of a full mesh would not: the idle members
# would still hold parity copies and Raft work. Joins only add, so one pass costs one join per hub.
# Per-hub load is constant: CONNS_PER_HUB closed-loop POST connections and ACCOUNTS_PER_HUB fresh accounts per
# hub, split over all load hosts, which start sending at the same wall-clock instant.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
load_run "${1:?usage: bench.sh RUN [SIZES]}"
SIZES=${2:-${SIZES:-1,2,4,8,16,32,40}}
STEP_SECONDS=${STEP_SECONDS:-120}       # send window per step; Lightsail metrics come in 5-minute points
CONNS_PER_HUB=${CONNS_PER_HUB:-32}
ACCOUNTS_PER_HUB=${ACCOUNTS_PER_HUB:-128}  # nobody fetches: keep each inbox below the hub's 5000-Yo cap (507)
ROUTE=${ROUTE:-mixed}                   # mixed: senders post through every hub; same: through the recipient's home
REG_BUDGET=${REG_BUDGET:-60}            # seconds for registration and lookups before the common start
DRAIN_MAX=${DRAIN_MAX:-90}              # seconds to wait for parity copies after a step
REBALANCE_MAX=${REBALANCE_MAX:-300}     # seconds to wait for the parity re-placement after a join
# FRESH=1 (default): every step on a new mesh. FRESH=0: one mesh grows by joins and keeps the earlier steps' Yos,
# which nobody fetches: from about k=3 on a 2 GB host stray.db outgrows the page cache and the disk is the limit.
FRESH=${FRESH:-1}
# REGIONAL=1 (meshes over several continents): a load host sends only to the step's hubs in its own region (EU =
# fsn1, nbg1, hel1), with CONNS_PER_HUB and ACCOUNTS_PER_HUB per such hub split over that region's load hosts.
REGIONAL=${REGIONAL:-0}
region() { case $1 in fsn1|nbg1|hel1) echo eu ;; *) echo "$1" ;; esac; }
METRIC_WAIT=${METRIC_WAIT:-240}         # Lightsail metrics trail by a few minutes
[[ $DRY_RUN == 1 || $PROVIDER == hetzner ]] && METRIC_WAIT=0
trap 'remind' EXIT

mapfile -t steps < <(tr ',' '\n' <<<"$SIZES" | awk -v max="$N_HUBS" '$1 >= 1 && $1 <= max' | sort -n | uniq)
(( ${#steps[@]} )) || die "no step size within 1..$N_HUBS"
(( steps[-1] == N_HUBS )) || steps+=("$N_HUBS")  # always end on the whole mesh
log "run $RUN: steps ${steps[*]} of $N_HUBS hubs, $N_LOAD load hosts, ${STEP_SECONDS}s each"
mapfile -t loads < <(hosts load | awk '{print $1}')
mapfile -t all_hubs < <(hosts hub | awk '{print $1}')
out=$STATE/steps-$(date -u +%H%M%S)
mkdir -p "$out"
ln -sfn "$(basename "$out")" "$STATE/steps"

log "resetting the mesh"
reset() { on_host "$1" reset-hub; }
PAR=16 each reset -- "${all_hubs[@]}"
found_mesh
size=1

# drain K MAX: seconds until no member of the first K hubs has parity copies queued, or null after MAX seconds.
drain() {
    local k=$1 max=$2 t0 pending n h
    t0=$(date +%s)
    while (( $(date +%s) - t0 < max )); do
        pending=0
        for h in "${all_hubs[@]:0:k}"; do
            n=$(on_host "$h" status | jq -r '.pending_parity_copies // 0') || n=1
            pending=$((pending + n))
        done
        if (( pending == 0 )); then echo $(( $(date +%s) - t0 )); return; fi
        sleep 2
    done
    echo null
}

for k in "${steps[@]}"; do
    if [[ $FRESH == 1 ]] && (( k > 1 )); then
        # A new mesh per step: no Yos from earlier steps on disk and no join re-placement of them.
        PAR=16 each reset -- "${all_hubs[@]:0:size}"
        found_mesh
        size=1
    fi
    (( k > size )) && grow_mesh $((size + 1)) "$k"
    size=$k
    SETTLED=1 wait_members "$k"
    # A join re-places the stored Yos (every record is queued for a parity check): measure only after that.
    rebalance=null
    if (( k > 1 )); then
        rebalance=$(drain "$k" "$REBALANCE_MAX")
        log "k=$k: join rebalance $rebalance s"
    fi
    dir=$out/k-$(printf %02d "$k"); mkdir -p "$dir"
    urls=$(hosts hub | awk -v k="$k" -v p="$HUB_PORT" '$3 <= k {printf "%shttp://%s:%s", (n++ ? "," : ""), $5, p}')
    conns=$(( (CONNS_PER_HUB * k + N_LOAD - 1) / N_LOAD ))
    accounts=$(( (ACCOUNTS_PER_HUB * k + N_LOAD - 1) / N_LOAD ))
    start=$(( $(date +%s%3N) + REG_BUDGET * 1000 ))
    log "step k=$k: $N_LOAD x ($conns connections, $accounts accounts), start $(date -u -d "@$((start / 1000))" +%T)"
    pids=()
    for g in "${loads[@]}"; do
        gurls=$urls gconns=$conns gaccounts=$accounts
        if [[ $REGIONAL == 1 ]]; then
            r=$(region "$(host_field "$g" 6)")
            gurls=$(hosts hub | while read -r _ _ i _ priv loc; do
                (( i <= k )) && [[ $(region "$loc") == "$r" ]] && printf 'http://%s:%s\n' "$priv" "$HUB_PORT"; done | paste -sd, || true)
            [[ -n $gurls ]] || continue
            nh=$(tr ',' '\n' <<<"$gurls" | wc -l)
            nl=$(hosts load | while read -r _ _ _ _ _ loc; do [[ $(region "$loc") == "$r" ]] && echo; done | wc -l || true)
            gconns=$(( (CONNS_PER_HUB * nh + nl - 1) / nl )); gaccounts=$(( (ACCOUNTS_PER_HUB * nh + nl - 1) / nl ))
            log "  $g ($r): $nh hubs, $gconns connections, $gaccounts accounts"
        fi
        on_host "$g" load --urls "$gurls" --accounts "$gaccounts" --connections "$gconns" --seconds "$STEP_SECONDS" \
            --route "$ROUTE" --threads 16 --receive "${RECEIVE:-1}" --start-at "$start" --json 1 >"$dir/gen-$g.json" 2>"$dir/gen-$g.err" &
        pids+=($!)
    done
    # CPU and steal across the send window, ending 2 s before it does: a generator that has ended has no /proc entry.
    for h in "${all_hubs[@]:0:k}" "${loads[@]}"; do
        on_host "$h" window $((start + 2000)) $((STEP_SECONDS - 4)) >"$dir/win-$h.json" 2>/dev/null &
        pids+=($!)
    done
    fail=0
    for p in "${pids[@]}"; do wait "$p" || fail=1; done
    (( fail == 0 )) || { tail -n 3 "$dir"/*.err >&2; die "step k=$k failed"; }
    # Replication backlog: how long until every member has no parity copies queued.
    drained=null
    if (( k == 1 )); then drained='"single hub"'  # parity.nodes = 2: one hub never places the second copy
    else drained=$(drain "$k" "$DRAIN_MAX"); fi
    jq -n --argjson k "$k" --argjson start "$start" --argjson secs "$STEP_SECONDS" --argjson drained "$drained" --argjson rebalance "$rebalance" \
        --argjson cph "$CONNS_PER_HUB" --argjson aph "$ACCOUNTS_PER_HUB" --arg route "$ROUTE" \
        --argjson n_load "$N_LOAD" --arg bundle "$BUNDLE" \
        '{k: $k, start_ms: $start, seconds: $secs, drain_s: $drained, rebalance_s: $rebalance, conns_per_hub: $cph,
          accounts_per_hub: $aph, route: $route, load_hosts: $n_load, bundle: $bundle}' >"$dir/meta.json"
    python3 "$CLOUD_DIR/report.py" "$out" --step "$dir" >&2
done

# Lightsail's own view: CPU and burst capacity per instance over each send window.
if [[ $YO_CLOUD_LOCAL != 1 && $PROVIDER != hetzner ]]; then
    (( METRIC_WAIT == 0 )) || { log "waiting ${METRIC_WAIT}s for Lightsail metrics"; sleep "$METRIC_WAIT"; }
    for dir in "$out"/k-*; do
        k=$(jq -r .k "$dir/meta.json"); start=$(jq -r .start_ms "$dir/meta.json")
        # Lightsail answers in 5-minute points even for --period 60: take the 5-minute periods around the window.
        from=$(( start / 1000 / 300 * 300 )); to=$(( (start / 1000 + STEP_SECONDS + 299) / 300 * 300 ))
        for h in "${all_hubs[@]:0:k}" "${loads[@]}"; do
            for m in CPUUtilization BurstCapacityPercentage; do
                aws_ls get-instance-metric-data --instance-name "$h" --metric-name "$m" --period 300 \
                    --start-time "$from" --end-time "$to" --unit Percent --statistics Minimum Average Maximum \
                    >"$dir/metric-$m-$h.json" || log "no $m for $h"
            done
        done
    done
fi
python3 "$CLOUD_DIR/report.py" "$out" --write "$STATE/results"
log "results: $STATE/results.md"
