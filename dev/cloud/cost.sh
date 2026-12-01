#!/usr/bin/env bash
# cost.sh N_HUBS N_LOAD HOURS [bundle] [region]: estimate from the current Lightsail bundle price.
# Lightsail bills an instance per hour up to its monthly price; this assumes HOURS_PER_MONTH=730 (dearer than 744).
set -euo pipefail
source "$(dirname "$0")/lib.sh"
n_hubs=${1:?usage: cost.sh N_HUBS N_LOAD HOURS [bundle] [region]}
n_load=${2:?}; hours=${3:?}
REGION=${5:-${REGION:-eu-north-1}}
BUNDLE=${4:-${BUNDLE:-$(default_bundle)}}
per_month=$(aws_ls get-bundles | jq -r --arg b "$BUNDLE" '.bundles[] | select(.bundleId == $b) | .price')
[[ -n $per_month ]] || die "no bundle $BUNDLE in $REGION"
python3 - "$n_hubs" "$n_load" "$hours" "$per_month" "$BUNDLE" "$REGION" "${HOURS_PER_MONTH:-730}" "$DRY_RUN" <<'PY'
import math, sys
hubs, load, hours, price = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4])
bundle, region, hpm = sys.argv[5], sys.argv[6], float(sys.argv[7])
n, hourly, billed = hubs + load, price / hpm, math.ceil(hours)
total = n * hourly * billed
print(f"{n} x {bundle} in {region}: ${price:.2f}/month = ${hourly:.4f}/h each")
print(f"estimate: {n} instances x ${hourly:.4f}/h x {billed} h = ${total:.2f}")
print(f"forgotten for a day: ${n * hourly * 24:.2f}, for a month: ${n * price:.2f} (stopped instances still bill)")
if sys.argv[8] == "1":
    print("DRY_RUN: fixture prices, not today's")
print("traffic over private addresses in one region is free; the bundle's transfer allowance covers the rest")
PY
