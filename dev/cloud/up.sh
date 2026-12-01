#!/usr/bin/env bash
# up.sh N_HUBS N_LOAD [region] [bundle]: create a run's Lightsail hosts, start the hub mesh on them, check it.
# Prints the run id. Teardown is mandatory: down.sh RUN (a stopped Lightsail instance still bills).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
n_hubs=${1:?usage: up.sh N_HUBS N_LOAD [region] [bundle]}
n_load=${2:?usage: up.sh N_HUBS N_LOAD [region] [bundle]}
REGION=${3:-${REGION:-eu-north-1}}
BUNDLE=${4:-${BUNDLE:-}}
if ! [[ $n_hubs =~ ^[1-9][0-9]*$ ]] || (( n_hubs > 64 )); then die "N_HUBS must be 1..64"; fi
if ! [[ $n_load =~ ^[1-9][0-9]*$ ]] || (( n_load > 16 )); then die "N_LOAD must be 1..16"; fi
for f in yo-hub rawload SHA256SUMS; do [[ -f $BIN_DIR/$f ]] || die "missing $BIN_DIR/$f: run build.sh"; done
(cd "$BIN_DIR" && sha256sum -c --quiet SHA256SUMS) || die "binaries differ from SHA256SUMS: run build.sh"

RUN=${RUN_ID:-r$(date -u +%m%d-%H%M%S)}
[[ $RUN =~ ^[a-z0-9-]{1,24}$ ]] || die "run id: lowercase letters, digits, dashes"
STATE=$YO_CLOUD_HOME/$RUN
[[ ! -e $STATE ]] || die "$STATE exists"
mkdir -p "$YO_CLOUD_HOME"; chmod 700 "$YO_CLOUD_HOME"
mkdir -m 700 "$STATE" "$STATE/logs"
if [[ $PROVIDER == hetzner ]]; then
    # Hetzner: REGION is a comma list of locations, host i of each role in location i (cycled); BUNDLE the hub type.
    REGION=${3:-${LOCATIONS:-hel1}}
    BUNDLE=${BUNDLE:-ccx13}; LOAD_TYPE=${LOAD_TYPE:-$BUNDLE}
else
[[ -n $BUNDLE ]] || BUNDLE=$(default_bundle)
[[ -n $BUNDLE ]] || die "no 2 vCPU / 2 GB Linux bundle in $REGION"
fi
AZ=${AZ:-${REGION}a}
if [[ -z ${HOST_IP:-} ]]; then
    if [[ $DRY_RUN == 1 ]]; then echo "+ curl -fsS https://checkip.amazonaws.com" >&2; HOST_IP=198.51.100.7
    else HOST_IP=$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]'); fi
fi
[[ $HOST_IP =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot tell this host's public IPv4 (set HOST_IP)"
cat >"$STATE/run.env" <<EOF
RUN=$RUN
REGION=$REGION
AZ=$AZ
BUNDLE=$BUNDLE
PROVIDER=$PROVIDER
LOAD_TYPE=${LOAD_TYPE:-$BUNDLE}
N_HUBS=$n_hubs
N_LOAD=$n_load
HOST_IP=$HOST_IP
DRY_RUN=$DRY_RUN
YO_CLOUD_LOCAL=$YO_CLOUD_LOCAL
CREATED=$(date -u +%FT%TZ)
EOF
echo "$RUN" >"$YO_CLOUD_HOME/last-run"
for (( i=1; i<=n_hubs; i++ )); do echo "$(hub_name "$i") hub $i"; done >"$STATE/plan.tsv"
for (( i=1; i<=n_load; i++ )); do echo "$(load_name "$i") load $i"; done >>"$STATE/plan.tsv"
log "run $RUN: $n_hubs hubs + $n_load load hosts, $BUNDLE in $AZ"
trap 'remind' EXIT

# Key pair: made here, only the public half goes to Lightsail.
ssh-keygen -q -t rsa -b 3072 -N '' -C "$TAG-$RUN" -f "$STATE/key"
if [[ $PROVIDER == hetzner ]]; then
    HC_KEY=$(hc POST /ssh_keys -d "$(jq -n --arg n "$TAG-$RUN" --arg k "$(cat "$STATE/key.pub")" --arg r "$RUN" \
        '{name: $n, public_key: $k, labels: {"yo-bench": $r}}')" | jq -r '.ssh_key.id // empty')
    [[ -n $HC_KEY ]] || die "ssh key upload failed"
else
aws_ls import-key-pair --key-pair-name "$TAG-$RUN" --public-key-base64 "file://$STATE/key.pub" >/dev/null
aws_ls tag-resource --resource-name "$TAG-$RUN" --tags "key=$TAG,value=$RUN" >/dev/null ||
    log "key pair not tagged; down.sh finds it by name"
fi

# User data: the dead-man switch stops the CPUs; only down.sh stops the bill.
cat >"$STATE/user-data.sh" <<EOF
#!/bin/bash
shutdown -h +$DEADMAN_MIN "yo-bench $RUN: dead-man switch (instances still bill until deleted)"
cat >/etc/sysctl.d/90-yo-bench.conf <<'CONF'
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.ip_local_port_range = 1024 65000
net.ipv4.tcp_tw_reuse = 1
fs.file-max = 2097152
CONF
sysctl --system >/dev/null
printf '* soft nofile 1048576\n* hard nofile 1048576\n' >/etc/security/limits.d/90-yo-bench.conf
EOF

create() { # create ROLE NAME...
    local role=$1; shift
    aws_ls create-instances --instance-names "$@" --availability-zone "$AZ" --blueprint-id ubuntu_24_04 \
        --bundle-id "$BUNDLE" --key-pair-name "$TAG-$RUN" --user-data "file://$STATE/user-data.sh" \
        --tags "key=$TAG,value=$RUN" "key=yo-role,value=$role" >/dev/null
}
mapfile -t hub_names < <(awk '$2 == "hub" {print $1}' "$STATE/plan.tsv")
mapfile -t load_names < <(awk '$2 == "load" {print $1}' "$STATE/plan.tsv")
if [[ $PROVIDER == hetzner ]]; then
    IFS=, read -ra locs <<<"$REGION"
    # NETWORK=1: one private network for the run (one zone); only the load hosts get a public IPv4 (projects have
    # a small primary IP limit), the hubs are reached through load-01 and talk over the private network.
    HC_NET=null
    if [[ ${NETWORK:-0} == 1 ]]; then
        HC_NET=$(hc POST /networks -d "$(jq -n --arg n "$TAG-$RUN" --arg r "$RUN" --arg z "${NETWORK_ZONE:-eu-central}" \
            '{name: $n, ip_range: "10.0.0.0/16", labels: {"yo-bench": $r},
              subnets: [{type: "cloud", network_zone: $z, ip_range: "10.0.0.0/24"}]}')" | jq -r '.network.id // empty')
        [[ -n $HC_NET ]] || die "network creation failed"
        echo "NETWORK=1" >>"$STATE/run.env"
    fi
    # GLOBAL=1: hosts in several network zones, none of them with a public address but one gateway per zone (a
    # private network can not span zones, and the project's primary IP limit is small). Zone Z has network
    # 10.Z.0.0/16; the gateways join the zones over WireGuard and each network routes the other zones to its gateway.
    # Every other host routes 10.0.0.0/8 to its network and is reached by ssh through its zone's gateway.
    zone_of() { case $1 in fsn1|nbg1|hel1) echo 1 ;; ash) echo 2 ;; hil) echo 3 ;; sin) echo 4 ;; *) die "zone of $1" ;; esac; }
    zone_names=(- eu-central us-east us-west ap-southeast)
    loc_of() { # loc_of ROLE INDEX
        local where=("${locs[@]}"); [[ $1 == load && -n ${LOAD_LOCATIONS:-} ]] && IFS=, read -ra where <<<"$LOAD_LOCATIONS"
        echo "${where[$(( ($2 - 1) % ${#where[@]} ))]}"
    }
    declare -A NETS=()
    if [[ ${GLOBAL:-0} == 1 ]]; then
        echo "GLOBAL=1" >>"$STATE/run.env"
        declare -A gw_loc=() gw_load=()
        # One load host per zone, and it is that zone's gateway too (it has the zone's only public address).
        while read -r _ role i; do l=$(loc_of "$role" "$i"); z=$(zone_of "$l"); [[ -n ${gw_loc[$z]:-} ]] || gw_loc[$z]=$l
            if [[ $role == load ]]; then [[ -z ${gw_load[$z]:-} ]] || die "GLOBAL: one load host per zone"; gw_load[$z]=1; fi
        done <"$STATE/plan.tsv"
        for z in "${!gw_loc[@]}"; do
            NETS[$z]=$(hc POST /networks -d "$(jq -n --arg n "$TAG-$RUN-z$z" --arg r "$RUN" --arg z "${zone_names[z]}" --arg ip "10.$z" \
                '{name: $n, ip_range: ($ip + ".0.0/16"), labels: {"yo-bench": $r},
                  subnets: [{type: "cloud", network_zone: $z, ip_range: ($ip + ".0.0/24")}]}')" | jq -r '.network.id // empty')
            [[ -n ${NETS[$z]} ]] || die "network for zone $z failed"
            [[ -n ${gw_load[$z]:-} ]] || die "GLOBAL: zone $z has no load host"
        done
    fi
    hc_create() { # hc_create NAME: role, index and type from the plan, location cycled over $REGION
        local name=$1 role i type out loc net=$HC_NET ud
        read -r _ role i loc < <(awk -v n="$name" '$1 == n' "$STATE/plan.tsv")
        local types; IFS=, read -ra types <<<"$BUNDLE"  # a comma list: host i gets type i (cycled)
        [[ $role == load ]] && IFS=, read -ra types <<<"$LOAD_TYPE"
        type=${types[$(( (i - 1) % ${#types[@]} ))]}
        local pub=true; [[ $HC_NET != null && $role == hub ]] && pub=false
        [[ -n $loc ]] || loc=$(loc_of "$role" "$i")
        ud=$(cat "$STATE/user-data.sh")
        if [[ ${GLOBAL:-0} == 1 ]]; then
            local z; z=$(zone_of "$loc"); net=${NETS[$z]}
            if [[ $role == load ]]; then
                ud+=$'\n''sysctl -w net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 >/dev/null'
                ud+=$'\n''{ apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q wireguard-tools; } >/var/log/yo-wg-install.log 2>&1'
            else
                pub=false
                ud+=$'\n'"for t in \$(seq 180); do ip route add 10.0.0.0/8 via 10.$z.0.1 2>/dev/null && break; sleep 1; done"
            fi
        fi
        out=$(hc POST /servers -d "$(jq -n --arg n "$name" --arg t "$type" --arg l "$loc" \
            --argjson k "$HC_KEY" --arg u "$ud" --arg r "$RUN" --arg role "$role" \
            --argjson pub "$pub" --argjson net "${net:-null}" \
            '{name: $n, server_type: $t, location: $l, image: "ubuntu-24.04", ssh_keys: [$k], user_data: $u,
              start_after_create: true, public_net: {enable_ipv4: $pub, enable_ipv6: false},
              labels: {"yo-bench": $r, "yo-role": $role}} + (if $net == null then {} else {networks: [$net]} end)')")
        jq -e '.server.id' <<<"$out" >/dev/null && return 0
        log "$name: create failed: $(jq -c '.error // .' <<<"$out")"; return 1
    }
    mapfile -t gw_names < <(awk '$2 == "gw" {print $1}' "$STATE/plan.tsv")
    PAR=8 each hc_create -- "${gw_names[@]}" "${hub_names[@]}" "${load_names[@]}" || die "server creation failed (limit?): down.sh $RUN"
else
for (( i=0; i<${#hub_names[@]}; i+=10 )); do create hub "${hub_names[@]:i:10}"; done
for (( i=0; i<${#load_names[@]}; i+=10 )); do create load "${load_names[@]:i:10}"; done
fi
loud "Instances created for run $RUN. From now on they bill until: $CLOUD_DIR/down.sh $RUN"

total=$(wc -l <"$STATE/plan.tsv")
log "waiting for $total instances to run"
for (( t=0; ; t++ )); do
    if [[ $PROVIDER == hetzner ]]; then
    # ssh address (public, else private) and the address the hosts use (private on a network, else public)
    hc_all servers "yo-bench=$RUN" | jq -r --argjson net "$(( ${NETWORK:-0} || ${GLOBAL:-0} ))" 'select(.status == "running")
        | (.public_net.ipv4.ip // null) as $pub | (.private_net[0].ip // null) as $priv
        | select(if $net == 1 then $priv != null else $pub != null end)
        | [.name, .labels["yo-role"], ($pub // $priv), (if $net == 1 then $priv else $pub end), (.location.name // .datacenter.location.name // "-")] | @tsv' \
        >"$STATE/running.tsv"
    else
    aws_ls get-instances | jq -r --arg r "$RUN" '.instances[]
        | select(any(.tags[]?; .key == "yo-bench" and .value == $r)) | select(.state.name == "running")
        | select(.publicIpAddress and .privateIpAddress)
        | [.name, (.tags[] | select(.key == "yo-role") | .value), .publicIpAddress, .privateIpAddress] | @tsv' \
        >"$STATE/running.tsv"
    fi
    (( $(wc -l <"$STATE/running.tsv") == total )) && break
    (( t < 120 )) || die "instances not running after 10 min"
    sleep 5
done
# hosts.tsv: name role index public private [location], in plan order. Hetzner: the public address twice.
awk 'NR == FNR {run[$1] = $3 " " $4 ($5 == "" ? "" : " " $5); next} {print $1, $2, $3, run[$1]}' "$STATE/running.tsv" "$STATE/plan.tsv" \
    >"$STATE/hosts.tsv"

mapfile -t names < <(awk '{print $1}' "$STATE/hosts.tsv")
if [[ $PROVIDER == hetzner && ${NETWORK:-0} == 1 ]]; then
    # Hosts with only a private address: ssh through load-01.
    jump=$(host_field "$(load_name 1)" 4)
    cat >"$STATE/ssh_config" <<EOF
Host 10.*
    ProxyCommand ssh -i $STATE/key -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR -o UserKnownHostsFile=$STATE/known_hosts -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -W %h:%p $SSH_USER@$jump
EOF
fi
if [[ $PROVIDER == hetzner && ${GLOBAL:-0} == 1 ]]; then
    # ssh to zone Z's private hosts through gateway Z.
    : >"$STATE/ssh_config"
    while read -r name _ z _; do
        cat >>"$STATE/ssh_config" <<EOF
Host 10.$z.*
    ProxyCommand ssh -i $STATE/key -o IdentitiesOnly=yes -o BatchMode=yes -o LogLevel=ERROR -o UserKnownHostsFile=$STATE/known_hosts -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -W %h:%p $SSH_USER@$(host_field "$name" 4)
EOF
    done < <(awk '$2 == "load" {print $1, $2, $6}' "$STATE/hosts.tsv" | while read -r n r l; do echo "$n $r $(zone_of "$l")"; done)
fi
mapfile -t hub_hosts < <(awk '$2 == "hub" {print $1}' "$STATE/hosts.tsv")

# Firewall: ssh from this host only; the hub and Murmur ports from this host and the run's own hosts.
# The hosts talk over their private addresses (the Lightsail VPC of this account, one /16 per region), so the
# rules name that /16 rather than one /32 per host (fewer CIDRs per rule, and it holds for any run size).
cidrs=$(awk -v me="$HOST_IP" '{split($5, a, "."); net[a[1] "." a[2] ".0.0/16"] = 1}
    END {printf "\"%s/32\"", me; for (n in net) printf ",\"%s\"", n}' "$STATE/hosts.tsv")
ports="[{\"fromPort\":22,\"toPort\":22,\"protocol\":\"tcp\",\"cidrs\":[\"$HOST_IP/32\"],\"ipv6Cidrs\":[]}"
for p in "$MURMUR_PORT" "$HUB_PORT"; do
    ports+=",{\"fromPort\":$p,\"toPort\":$p,\"protocol\":\"tcp\",\"cidrs\":[$cidrs],\"ipv6Cidrs\":[]}"
done
ports+="]"
jq -e . <<<"$ports" >/dev/null
# Parallel calls fail with "trouble with your network settings" (InvalidInputException): one at a time, retried.
firewall() {
    for t in 1 2 3 4 5 6; do
        aws_ls put-instance-public-ports --instance-name "$1" --port-infos "$ports" >/dev/null && return 0
        log "$1: firewall call failed ($t), retrying"; sleep $((t * 3))
    done
    return 1
}
if [[ $PROVIDER == hetzner ]]; then
    # One firewall for the run, applied by label: ssh from this host, the Murmur, hub and binary fan-out ports and
    # ICMP from this host and the run's own addresses only.
    srcs=$(awk -v me="$HOST_IP" 'BEGIN {printf "\"%s/32\"", me} $4 !~ /^10\./ {printf ",\"%s/32\"", $4}' "$STATE/hosts.tsv")
    rules="[{\"direction\":\"in\",\"protocol\":\"tcp\",\"port\":\"22\",\"source_ips\":[\"$HOST_IP/32\"]}"
    for p in "$MURMUR_PORT" "$HUB_PORT" "$FANOUT_PORT"; do
        rules+=",{\"direction\":\"in\",\"protocol\":\"tcp\",\"port\":\"$p\",\"source_ips\":[$srcs]}"
    done
    rules+=",{\"direction\":\"in\",\"protocol\":\"icmp\",\"source_ips\":[$srcs]}"
    rules+=",{\"direction\":\"in\",\"protocol\":\"udp\",\"port\":\"51820\",\"source_ips\":[$srcs]}]"
    out=$(hc POST /firewalls -d "$(jq -n --arg n "$TAG-$RUN" --arg r "$RUN" --argjson rules "$rules" \
        '{name: $n, labels: {"yo-bench": $r}, rules: $rules,
          apply_to: [{type: "label_selector", label_selector: {selector: ("yo-bench=" + $r)}}]}')")
    jq -e '.firewall.id' <<<"$out" >/dev/null || die "firewall: $(jq -c '.error // .' <<<"$out")"
else
PAR=1 each firewall -- "${names[@]}"
fi

gw_ssh() { local n=$1; shift; # shellcheck disable=SC2046,SC2029
    ssh $(ssh_opts) "$SSH_USER@$(host_field "$n" 4)" "$@"; }
if [[ $PROVIDER == hetzner && ${GLOBAL:-0} == 1 ]]; then
    mapfile -t gws < <(awk '$2 == "load" {print $1}' "$STATE/hosts.tsv")
    gz() { zone_of "$(host_field "$1" 6)"; }
    log "gateways: waiting for ssh and wireguard-tools"
    gw_ready() {
        for _ in $(seq 60); do
            gw_ssh "$1" 'cloud-init status --wait >/dev/null; command -v wg >/dev/null || { DEBIAN_FRONTEND=noninteractive apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q wireguard-tools; } >/dev/null 2>&1; command -v wg' 2>/dev/null && return 0
            sleep 5
        done; return 1
    }
    PAR=8 each gw_ready -- "${gws[@]}" >/dev/null || die "a gateway is not ready"
    declare -A wgpub=()
    for g in "${gws[@]}"; do
        wgpub[$g]=$(gw_ssh "$g" 'umask 077; [[ -f /root/wg.key ]] || wg genkey >/root/wg.key; wg pubkey </root/wg.key')
    done
    for g in "${gws[@]}"; do
        z=$(gz "$g")
        cmd="sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0;"
        cmd+=' for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 >$f; done;'
        cmd+=" ip link add wg0 type wireguard 2>/dev/null; wg set wg0 private-key /root/wg.key listen-port 51820;"
        for o in "${gws[@]}"; do
            [[ $o == "$g" ]] && continue
            cmd+=" wg set wg0 peer ${wgpub[$o]} endpoint $(host_field "$o" 4):51820 allowed-ips 10.$(gz "$o").0.0/16 persistent-keepalive 25;"
        done
        cmd+=" ip addr replace 10.255.0.$z/32 dev wg0; ip link set wg0 mtu 1420 up;"
        for o in "${gws[@]}"; do [[ $o == "$g" ]] || cmd+=" ip route replace 10.$(gz "$o").0.0/16 dev wg0 src $(priv_of "$g");"; done
        cmd+=" iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null ||"
        cmd+=" iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
        gw_ssh "$g" "$cmd" || die "wireguard on $g failed"
    done
    # Each zone's network sends the other zones to its gateway.
    nets=$(hc_all networks "yo-bench=$RUN")
    for g in "${gws[@]}"; do
        z=$(gz "$g")
        nid=$(jq -r --arg n "$TAG-$RUN-z$z" 'select(.name == $n) | .id' <<<"$nets")
        for o in "${gws[@]}"; do
            [[ $o == "$g" ]] && continue
            for t in $(seq 15); do  # the network is locked while its previous action runs
                out=$(hc POST "/networks/$nid/actions/add_route" -d "{\"destination\":\"10.$(gz "$o").0.0/16\",\"gateway\":\"$(priv_of "$g")\"}")
                jq -e '.action.id' <<<"$out" >/dev/null && break
                sleep 2
            done
            jq -e '.action.id' <<<"$out" >/dev/null || die "route in zone $z: $(jq -c '.error // .' <<<"$out")"
        done
    done
    for g in "${gws[@]}"; do
        for o in "${gws[@]}"; do
            [[ $o == "$g" ]] || gw_ssh "$g" "ping -c 2 -W 2 -q $(priv_of "$o") >/dev/null" || log "gateway $g cannot reach $o over wireguard"
        done
    done
fi
ready() { # ssh answers and cloud-init (user data, dead-man switch) is done
    local name=$1
    if [[ $YO_CLOUD_LOCAL == 1 ]]; then mkdir -p "$(root_of "$name")"; return; fi
    if [[ $DRY_RUN == 1 ]]; then echo "+ ssh $SSH_USER@$(host_field "$name" 4) cloud-init status --wait" >&2; return; fi
    for _ in $(seq 60); do
        # shellcheck disable=SC2046,SC2029
        ssh $(ssh_opts) "$SSH_USER@$(host_field "$name" 4)" \
            "cloud-init status --wait >/dev/null; mkdir -p $REMOTE_ROOT/bin" 2>/dev/null && return 0
        sleep 5
    done
    log "no ssh to $name"; return 1
}
log "waiting for ssh"
PAR=16 each ready -- "${names[@]}"

# Binaries: one upload to hub-1, which serves them on its private address while the others fetch.
first=$(hub_name 1)
put_node() { put "$1" "$CLOUD_DIR/node.sh" node.sh; }
PAR=16 each put_node -- "${names[@]}"
for f in yo-hub rawload SHA256SUMS; do put "$first" "$BIN_DIR/$f" "bin/$f"; done
on_host "$first" verify yo-hub rawload
on_host "$first" serve "$(priv_of "$first")" "$FANOUT_PORT"
fetch() {
    local name=$1 file=yo-hub
    [[ $(host_field "$name" 2) == gw ]] && return 0
    [[ $(host_field "$name" 2) == load ]] && file=rawload
    on_host "$name" fetch "http://$(priv_of "$first"):$FANOUT_PORT" "$file" && return 0
    log "$name: fetch over the private network failed, uploading from here"
    put "$name" "$BIN_DIR/$file" "bin/$file" && put "$name" "$BIN_DIR/SHA256SUMS" bin/SHA256SUMS &&
        on_host "$name" verify "$file"
}
log "distributing binaries"
PAR=16 each fetch -- "${names[@]:1}"
on_host "$first" unserve

# Hub configs, generated here (same as dev/murmur-local.sh, with each host's private address and seeds).
"$BIN_DIR/yo-hub" test-keys "$STATE/keys" >/dev/null
seeds=$(awk -v p="$MURMUR_PORT" '$2 == "hub" && $3 <= 3 {printf "%s%s:%s", (n++ ? "," : ""), $5, p}' "$STATE/hosts.tsv")
configure() {
    local name=$1 i root conf
    i=$(host_field "$name" 3); root=$(root_of "$name"); conf=$STATE/conf/hub-$i
    python3 "$CLOUD_DIR/config.py" "$REPO/server/hub/murmur.toml" "$conf" "$i" "$(priv_of "$name")" \
        "$MURMUR_PORT" "$HUB_PORT" "$root/hub/data" "$seeds"
    for f in hub.toml murmur.toml; do put "$name" "$conf/$f" "hub/$f"; done
    for f in hub.key server.cert zk.params ohttp.key; do put "$name" "$STATE/keys/$f" "hub/keys/$f"; done
}
PAR=16 each configure -- "${hub_hosts[@]}"

log "founding the mesh on hub-1, then joining hubs 2..$n_hubs ($JOIN_PARALLEL at a time)"
found_mesh
(( n_hubs > 1 )) && grow_mesh 2 "$n_hubs"
SETTLED=1 wait_members "$n_hubs"
on_host "$first" status | tee "$STATE/status-up.json" | jq -c '{role, lag, members: [.members[] | .id]}'
log "mesh up: $n_hubs members. Next: $CLOUD_DIR/bench.sh $RUN"
echo "$RUN"
