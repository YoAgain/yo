#!/usr/bin/env bash
# chaos.sh RUN [SECONDS]: the real Yo test (yo-chaos) on a run's mesh. One yo-chaos per load host against ALL hubs
# (accounts spread round robin over the hubs: each fetches at its home hub and sends through any), a distinct seed
# per host, client faults on, no crashes or restarts (the hubs are remote). Each host's whole output lands in
# ~/.cache/yo-cloud/RUN/chaos-TIME/<location>-<n>.log; the summary (must arrive / lost / violations / latency) is
# printed and written to summary.txt there.
#   ACCOUNTS=200 THREADS=8 FAULTS=20 SEED=<base> OWN=1 (--own: the hubs are this run's, no limits) EXTRA="..."
set -euo pipefail
source "$(dirname "$0")/lib.sh"
load_run "${1:?usage: chaos.sh RUN [SECONDS]}"
SECS=${2:-600}
ACCOUNTS=${ACCOUNTS:-200}
THREADS=${THREADS:-8}
FAULTS=${FAULTS:-20}
SEED=${SEED:-$(date +%s)}
OWN=${OWN:-1}
[[ -x $BIN_DIR/yo-chaos ]] || die "missing $BIN_DIR/yo-chaos: run build.sh"
(cd "$BIN_DIR" && grep ' yo-chaos$' SHA256SUMS | sha256sum -c --quiet -) || die "yo-chaos differs from SHA256SUMS"
out=$STATE/chaos-$(date -u +%H%M%S)
mkdir -p "$out"
mapfile -t loads < <(hosts load | awk '{print $1}')
urls=$(hosts hub | awk -v p="$HUB_PORT" '{printf "%shttp://%s:%s", (n++ ? "," : ""), $5, p}')
own=(); [[ $OWN == 1 ]] && own=(--own)
on() { local n=$1; shift; # shellcheck disable=SC2046,SC2029
    ssh $(ssh_opts) "$SSH_USER@$(host_field "$n" 4)" "$@"; }
label() { echo "$(host_field "$1" 6)-$(host_field "$1" 3)"; }

log "copying yo-chaos to ${#loads[@]} load hosts"
cp_chaos() {
    put "$1" "$BIN_DIR/yo-chaos" bin/yo-chaos && put "$1" "$BIN_DIR/SHA256SUMS" bin/SHA256SUMS.chaos &&
        on "$1" "cd $REMOTE_ROOT/bin && chmod 755 yo-chaos && grep ' yo-chaos\$' SHA256SUMS.chaos | sha256sum -c --quiet -"
}
PAR=8 each cp_chaos -- "${loads[@]}"

log "starting yo-chaos: ${#loads[@]} x $ACCOUNTS accounts, $THREADS threads, ${SECS}s, faults $FAULTS, seeds $SEED+i"
i=0
for l in "${loads[@]}"; do
    i=$((i + 1))
    args="--urls $urls --accounts $ACCOUNTS --threads $THREADS --seconds $SECS --faults $FAULTS --crashes 0 --restarts 0 --seed $((SEED + i)) ${own[*]} ${EXTRA:-}"
    echo "$(label "$l") $args" | sed 's|http://[^, ]*|HUB|g; s|HUB\(,HUB\)*|<all hubs>|' >>"$out/args.txt"
    on "$l" "mkdir -p $REMOTE_ROOT/chaos && cd $REMOTE_ROOT/chaos && rm -f out exit && ulimit -n 65536 &&
        (nohup sh -c 'bin=\$1; shift; \"\$bin\" \"\$@\" >out 2>&1; echo \$? >exit' _ $REMOTE_ROOT/bin/yo-chaos $args </dev/null >/dev/null 2>&1 &)"
done

log "waiting (up to $((SECS + 900)) s for the drain and ledger)"
deadline=$(( $(date +%s) + SECS + 900 ))
while :; do
    done_n=0
    for l in "${loads[@]}"; do on "$l" "test -f $REMOTE_ROOT/chaos/exit" 2>/dev/null && done_n=$((done_n + 1)); done
    (( done_n == ${#loads[@]} )) && break
    (( $(date +%s) < deadline )) || { log "timeout: $done_n of ${#loads[@]} finished; collecting what is there"; break; }
    sleep 20
done

for l in "${loads[@]}"; do
    on "$l" "cat $REMOTE_ROOT/chaos/out; echo; echo \"exit status: \$(cat $REMOTE_ROOT/chaos/exit 2>/dev/null || echo running)\"" \
        | sed -E 's#https?://[0-9.]+:[0-9]+#HUB#g' >"$out/$(label "$l").log" || true
done
{
    for l in "${loads[@]}"; do
        f=$out/$(label "$l").log
        echo "== $(label "$l"): $(grep -c '^VIOLATION' "$f" || true) violations ($(grep -ciE '^VIOLATION.*(twice|again|duplicate|out of order)' "$f" || true) dup/order)"
        grep -E '^(chaos:|ledger:|latency:|done in|exit status:)' "$f" || true
        grep -E '^  (error|fault|refused|retry|5[0-9][0-9]|4[0-9][0-9])' "$f" | head -12 || true
        grep -E '^VIOLATION' "$f" | head -5 || true
    done
} | tee "$out/summary.txt"
echo "$out"
