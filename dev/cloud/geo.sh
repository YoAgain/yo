#!/usr/bin/env bash
# geo.sh RUN [SECONDS]: global latency on a run with one hub and one load host per location
# (PROVIDER=hetzner up.sh N N fsn1,ash,hil,sin,hel1). Every load host L runs one `rawload bench` process per hub X:
# its accounts are homed at L's own hub and every Yo is posted through X (X = L's hub: same-hub delivery), the
# receivers long-poll L's hub. Delivery = POST sent -> receipt, one clock. For X far away it includes the client's
# own leg L -> X, about RTT(L, X)/2: geo-report.py shows it raw and minus half the measured ping RTT.
# Meanwhile every hub's status (role, lag, parity backlog) is sampled every 5 s, each load host also runs a closed-loop
# rawload over all hubs (route mixed, TP_CONNS connections; 0 = off), and with CHAOS=1 one non-leader hub that is no
# load host's home is killed -9 at 1/3 of the window and the leader at 1/2, each restarted 60 s later.
# A load host's home hub is the first hub in its location; hubs are labelled LOCATION-hN (several per location).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
load_run "${1:?usage: geo.sh RUN [SECONDS]}"
SECS=${2:-600}
RATE=${RATE:-10}          # Yos/s per flow (load host x hub)
ACTIVE=${ACTIVE:-20}      # accounts per flow, registered one at a time (the synced write latency sample)
out=$STATE/geo-$(date -u +%H%M%S)
mkdir -p "$out"
mapfile -t hubs < <(hosts hub | awk '{print $1}')
mapfile -t loads < <(hosts load | awk '{print $1}')
on() { local n=$1; shift; # shellcheck disable=SC2046,SC2029
    ssh $(ssh_opts) "$SSH_USER@$(host_field "$n" 4)" "$@"; }
TP_CONNS=${TP_CONNS:-16}
CHAOS=${CHAOS:-1}
label() { if [[ $(host_field "$1" 2) == hub ]]; then echo "$(host_field "$1" 6)-h$(host_field "$1" 3)"; else host_field "$1" 6; fi; }
# home: the last hub in the load host's location (hub-1 founds the mesh and usually leads)
home_of() { local loc; loc=$(host_field "$1" 6); hosts hub | awk -v l="$loc" '$6 == l {h = $1} END {print h}'; }
region() { case $1 in fsn1|nbg1|hel1) echo eu ;; *) echo "$1" ;; esac; }
# via hubs: the first hub of each location (VIA=all: every hub)
mapfile -t vias < <(if [[ ${VIA:-first} == all ]]; then printf '%s\n' "${hubs[@]}"; else hosts hub | awk '!seen[$6]++ {print $1}'; fi)
for l in "${loads[@]}"; do [[ -n $(home_of "$l") ]] || die "no hub in $(host_field "$l" 6) for $l"; done
for n in "${hubs[@]}" "${loads[@]}"; do echo "$(host_field "$n" 2) $(label "$n")"; done >"$out/hosts.txt"
for n in "${vias[@]}"; do echo "via $(label "$n")"; done >>"$out/hosts.txt"
for n in "${loads[@]}"; do echo "home $(label "$n") $(label "$(home_of "$n")")"; done >>"$out/hosts.txt"

log "ping matrix"
for l in "${loads[@]}"; do
    for h in "$(home_of "$l")" "${vias[@]}"; do
        rtt=$(on "$l" "ping -c 10 -i 0.2 -q $(priv_of "$h")" | awk -F/ '/^rtt/ {print $5}')
        echo "$(label "$l") $(label "$h") $rtt"
    done
done | tee "$out/rtt.txt" >&2

poll() {
    local end=$(( $(date +%s) + SECS + ${LATE_DRAIN:-600} + 300 ))
    while (( $(date +%s) < end )); do
        for h in "${hubs[@]}"; do
            s=$(on_host "$h" status 2>/dev/null) || s='{"error":"no status"}'
            jq -c --arg loc "$(label "$h")" --argjson t "$(date +%s)" '{t: $t, loc: $loc} + .' <<<"$s" || true
        done >>"$out/status.jsonl"
        sleep 5
    done
}
poll & poller=$!

log "flows: ${#loads[@]} load hosts x ${#vias[@]} via hubs, $RATE Yos/s each, ${SECS}s"
pids=()
for (( i=0; i<${#loads[@]}; i++ )); do
    l=${loads[i]}; hh=$(home_of "$l"); home=http://$(priv_of "$hh"):$HUB_PORT
    if (( TP_CONNS > 0 )); then
        # closed-loop load on the hubs of the load host's own region (route mixed among them)
        all=$(hosts hub | while read -r _ _ _ _ priv loc; do [[ $(region "$loc") == "$(region "$(host_field "$l" 6)")" ]] &&
            printf 'http://%s:%s\n' "$priv" "$HUB_PORT"; done | paste -sd, || true)
        on "$l" "cd $REMOTE_ROOT && ulimit -n 65536 && bin/rawload --urls $all --route mixed --accounts 64 \
            --connections $TP_CONNS --threads 8 --seconds $SECS --json 1" >"$out/tp-$(label "$l").json" 2>"$out/tp-$i.err" &
        pids+=($!)
    fi
    targets=("$hh"); for v in "${vias[@]}"; do [[ $v == "$hh" ]] || targets+=("$v"); done  # same hub first
    for (( j=0; j<${#targets[@]}; j++ )); do
        x=http://$(priv_of "${targets[j]}"):$HUB_PORT
        if [[ ${targets[j]} == "$hh" ]]; then urls=$home via=0; else urls=$home,$x via=1; fi
        cmds=$(jq -nc --argjson s "$SECS" --argjson r "$RATE" '{op:"phase",name:"geo",seconds:$s,connections:16,rate:$r,route:"same",blobs:false}')
        # two reports: after a 60 s drain, and after LATE_DRAIN more seconds (what was late, not lost)
        cmds+=$'\n{"op":"drain","seconds":60}\n{"op":"report"}\n'"{\"op\":\"drain\",\"seconds\":${LATE_DRAIN:-600}}"$'\n{"op":"report"}\n{"op":"quit"}'
        on "$l" "cd $REMOTE_ROOT && ulimit -n 65536 && printf '%s\n' '$cmds' | env YO_BENCH_URLS=$urls YO_BENCH_HOMES=1 \
            YO_BENCH_VIA=$via YO_BENCH_BASE=$(( (i * 10 + j) * 100000 + RANDOM )) YO_BENCH_REG_PAR=1 bin/rawload bench 1 $ACTIVE 0" \
            >"$out/flow-$(label "$l")-via-$(label "${targets[j]}").jsonl" 2>"$out/flow-$i-$j.err" &
        pids+=($!)
    done
done
chaos() {
    local t0 victim leader h homes
    t0=$(date +%s)
    homes=$(for l in "${loads[@]}"; do home_of "$l"; done)
    leader_now() { for h in "${hubs[@]}"; do [[ $(on_host "$h" status 2>/dev/null | jq -r .role) == leader ]] && { echo "$h"; return 0; }; done; return 0; }
    sleep $(( SECS / 3 ))
    leader=$(leader_now)
    # a via hub that is neither leader nor anyone's home, across the ocean if possible (ash)
    victim=$(for h in "${vias[@]}"; do [[ $h != "$leader" ]] && ! grep -qx "$h" <<<"$homes" && echo "$(host_field "$h" 6) $h"; done |
        sort -k1,1 | awk '{v[NR] = $2} $1 == "ash" {a = $2} END {print (a != "" ? a : v[NR])}' || true)
    for pair in "non-leader $victim" "leader @"; do
        read -r what victim <<<"$pair"
        if [[ $victim == @ ]]; then sleep $(( SECS / 2 - SECS / 3 - 60 )); victim=$(leader_now); fi
        echo "t+$(( $(date +%s) - t0 )) kill -9 $what $(label "$victim")"
        on_host "$victim" kill9 || echo "kill of $(label "$victim") failed"
        sleep 60
        on_host "$victim" files >"$out/files-before-restart-$(label "$victim").txt" 2>&1 || true
        echo "t+$(( $(date +%s) - t0 )) restart $(label "$victim")"
        if ! on_host "$victim" start-hub restart >"$out/restart-$(label "$victim").txt" 2>&1; then
            echo "t+$(( $(date +%s) - t0 )) restart of $(label "$victim") FAILED (output in restart-$(label "$victim").txt)"
            on_host "$victim" files >"$out/files-after-failed-restart-$(label "$victim").txt" 2>&1 || true
            sleep 10
            on_host "$victim" start-hub restart >>"$out/restart-$(label "$victim").txt" 2>&1 &&
                echo "t+$(( $(date +%s) - t0 )) second restart of $(label "$victim") ok" ||
                echo "t+$(( $(date +%s) - t0 )) second restart of $(label "$victim") FAILED too"
        fi
    done
}
if [[ $CHAOS == 1 ]]; then chaos >"$out/chaos.txt" 2>&1 & chaos_pid=$!; fi
fail=0
for p in "${pids[@]}"; do wait "$p" || fail=1; done
[[ -n ${chaos_pid:-} ]] && wait "$chaos_pid"
log "flows done (fail=$fail); sampling status 60 s more"
sleep 60
kill "$poller" 2>/dev/null || true
wait "$poller" 2>/dev/null || true
for h in "${hubs[@]}"; do on_host "$h" log 3000 >"$out/log-$(label "$h").txt" 2>/dev/null || true; done
# Where are the Yos still missing after the long drain? Every hub's stray.db is searched for their envelopes.
for f in "$out"/flow-*.jsonl; do jq -s -r '[.[] | select(.phases)] | last | .lost_list[]?.token' "$f"; done 2>/dev/null |
    sort -u >"$out/lost-tokens.txt" || true
# (only the last report's list counts: tokens of Yos that arrived late are filtered out below by geo-report)
if [[ -s $out/lost-tokens.txt ]]; then
    log "searching $(wc -l <"$out/lost-tokens.txt") missing Yos on every hub"
    fy() { on_host "$1" find-yos <"$out/lost-tokens.txt" >"$out/where-$(label "$1").jsonl" 2>&1 || true; }
    PAR=16 each fy -- "${hubs[@]}" || true
fi
python3 "$CLOUD_DIR/geo-report.py" "$out" | tee "$out/results.md" >&2
echo "$out"
