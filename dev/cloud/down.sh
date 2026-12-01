#!/usr/bin/env bash
# down.sh RUN | down.sh --all: delete every Lightsail instance and key pair tagged yo-bench=RUN (or any yo-bench
# run, in every region), then list what is left and fail loudly unless nothing is.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
target=${1:?usage: down.sh RUN | down.sh --all}
regions=()
if [[ $target == --all ]]; then
    RUN=""; STATE=""
    REGION=${REGION:-us-east-1}
    # Only the regions the account may use (an SCP denies the rest, and a denied list call would abort).
    read -ra regions <<<"${YO_CLOUD_REGIONS:-eu-north-1 us-east-1}"
else
    RUN=$target; STATE=$YO_CLOUD_HOME/$RUN
    if [[ -f $STATE/run.env ]]; then load_run "$RUN"; regions=("$REGION")
    else
        log "no local state for $RUN: searching every region"
        REGION=${REGION:-us-east-1}
        # Only the regions the account may use (an SCP denies the rest, and a denied list call would abort).
        read -ra regions <<<"${YO_CLOUD_REGIONS:-eu-north-1 us-east-1}"
    fi
fi

# Local test runs: stop the processes by PID first.
if [[ -n $STATE && $YO_CLOUD_LOCAL == 1 && -f $STATE/hosts.tsv ]]; then
    while read -r name _; do
        if [[ -f $(root_of "$name")/node.sh ]]; then on_host "$name" stop-hub; on_host "$name" unserve; fi
    done <"$STATE/hosts.tsv"
fi

if [[ $PROVIDER == hetzner || ${HETZNER:-0} == 1 ]]; then
    # Hetzner: servers, then (once nothing uses them) firewalls, ssh keys and primary IPs labelled yo-bench[=RUN].
    sel=yo-bench${RUN:+=$RUN}
    hc_left() { for kind in servers firewalls ssh_keys primary_ips networks; do hc_all "$kind" "$sel" | jq -r --arg k "$kind" '$k + " " + (.id|tostring) + " " + .name'; done; }
    for (( t=0; t<30; t++ )); do
        mapfile -t found < <(hc_left)
        (( ${#found[@]} )) || break
        for item in "${found[@]}"; do
            read -r kind id name <<<"$item"
            if [[ $kind != servers ]] && grep -q '^servers ' < <(printf '%s\n' "${found[@]}"); then continue; fi
            log "deleting $kind $name"
            hc DELETE "/$kind/$id" >/dev/null || true
        done
        [[ $DRY_RUN == 1 ]] && break
        sleep 5
    done
    mapfile -t found < <(hc_left)
    if (( ${#found[@]} )); then loud "STILL THERE (billing!): ${found[*]}"; exit 1; fi
    if [[ -n $STATE && -d $STATE ]]; then
        for s in "$STATE"/cm-*; do [[ -S $s ]] && ssh -O exit -o ControlPath="$s" x 2>/dev/null; done
        rm -f "$STATE/key"; date -u +%FT%TZ >"$STATE/down"
    fi
    log "nothing labelled $sel is left in the Hetzner project"
    exit 0
fi

paged() { # paged CMD KEY: every page of a Lightsail list call
    local token="" page
    while :; do
        if [[ -n $token ]]; then page=$(aws_ls "$1" --page-token "$token"); else page=$(aws_ls "$1"); fi
        jq -c --arg k "$2" '.[$k][]' <<<"$page"
        token=$(jq -r '.nextPageToken // empty' <<<"$page")
        [[ -n $token ]] || break
    done
}
# shellcheck disable=SC2016  # jq variables
ours='any(.tags[]?; .key == "yo-bench" and ($run == "" or .value == $run))'
list() { # list REGION: "instance NAME" / "key NAME" lines for what is ours
    REGION=$1
    paged get-instances instances | jq -r --arg run "$RUN" "select($ours) | \"instance \" + .name"
    paged get-key-pairs keyPairs | jq -r --arg run "$RUN" --arg prefix "yo-bench-$RUN" \
        "select($ours or (.name | startswith(\$prefix))) | \"key \" + .name"
}
for region in "${regions[@]}"; do
    REGION=$region
    mapfile -t found < <(list "$region")
    (( ${#found[@]} )) || continue
    log "$region: deleting ${#found[@]} resources"
    for item in "${found[@]}"; do
        read -r kind name <<<"$item"
        if [[ $kind == instance ]]; then
            aws_ls delete-instance --instance-name "$name" --force-delete-add-ons >/dev/null &
        fi
    done
    wait
    for item in "${found[@]}"; do
        read -r kind name <<<"$item"
        [[ $kind == key ]] && aws_ls delete-key-pair --key-pair-name "$name" >/dev/null
    done
done

left=()
for (( t=0; t<60; t++ )); do
    left=()
    for region in "${regions[@]}"; do
        while read -r item; do [[ -n $item ]] && left+=("$region $item"); done < <(list "$region")
    done
    (( ${#left[@]} == 0 )) && break
    [[ $DRY_RUN == 1 ]] && break
    sleep 10
done
if (( ${#left[@]} )); then
    loud "STILL THERE (billing!): ${left[*]}  -> delete them in the Lightsail console"
    exit 1
fi
if [[ -n $STATE && -d $STATE ]]; then
    for s in "$STATE"/cm-*; do [[ -S $s ]] && ssh -O exit -o ControlPath="$s" x 2>/dev/null; done
    rm -f "$STATE/key"
    date -u +%FT%TZ >"$STATE/down"
fi
log "nothing tagged yo-bench${RUN:+=$RUN} is left in ${regions[*]}"
