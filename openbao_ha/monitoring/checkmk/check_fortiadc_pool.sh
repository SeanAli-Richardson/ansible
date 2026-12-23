#!/usr/bin/env bash
# check_fortiadc_pool.sh — FortiADC pool-member state via the FortiOS REST API
# (v2). Run from the CheckMK server (or bastion) that can reach the ADC.
# Requires a read-only API user on the FortiADC; token stored in a 0600 file.
# NOTE: field names below follow FortiOS 7.x API v2 — verify against your
# FortiADC version once and adjust the two grep/python snippets if needed.
set -u

ADC="${BAO_ADC:-https://172.16.20.10}"                 # ADC management address
POOL="${BAO_ADC_POOL:-openbao}"                        # pool object name
TOKEN_FILE="${BAO_ADC_TOKEN_FILE:-/opt/checkmk/openbao/fortiadc-token}"
CRIT_DOWN="${BAO_ADC_CRIT_DOWN:-3}"                    # members down → CRIT
WARN_DOWN="${BAO_ADC_WARN_DOWN:-2}"

[ -r "$TOKEN_FILE" ] || { echo "UNKNOWN - ADC token not readable at $TOKEN_FILE"; exit 3; }
TK=$(head -n1 "$TOKEN_FILE" | tr -d '[:space:]')

resp=$(curl -sS --cacert /etc/ssl/certs/ca-certificates.crt -H "Authorization: Bearer $TK" \
        --max-time 10 "$ADC/api/v2/monitor/pool/$POOL" 2>/dev/null)
[ -z "$resp" ] && { echo "CRIT - FortiADC pool $POOL: API unreachable at $ADC (ADC down or bad token?)"; exit 2; }

# Member states: the pool JSON carries "status":"up"/"down" (and sometimes
# "degraded") per member. Count defensively.
read -r up down deg < <(python3 - "$resp" <<'EOF'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print("0 0 0"); sys.exit()
members = d.get("data", {}).get("members") or d.get("data", {}).get("member") or []
up = down = deg = 0
for m in members:
    s = str(m.get("status", "")).lower()
    if "up" in s and "down" not in s: up += 1
    elif "down" in s: down += 1
    elif "deg" in s: deg += 1
    else: down += 1      # unknown/undrained counts as down
print(up, down, deg)
EOF
)

total=$((up + down + deg))
if [ "$total" -eq 0 ]; then
  echo "UNKNOWN - FortiADC pool $POOL: no members parsed (API shape changed? check raw response)"
  exit 3
fi
if [ "$down" -ge "$CRIT_DOWN" ]; then
  echo "CRIT - FortiADC pool $POOL: $down/$total members DOWN ($up up, $deg degraded) — below-quorum risk, check nodes NOW"
  exit 2
fi
if [ "$down" -ge "$WARN_DOWN" ]; then
  echo "WARN - FortiADC pool $POOL: $down/$total members down ($up up, $deg degraded) — quorum holds but margin is thin"
  exit 1
fi
if [ "$up" -eq 0 ]; then
  echo "WARN - FortiADC pool $POOL: no UP member (election window or all standbys sealed?) — check cluster"
  exit 1
fi
echo "OK - FortiADC pool $POOL: $up up, $deg degraded, $down down (of $total)"
echo " | fortiadc_up=$up;0:1 fortiadc_down=$down;$WARN_DOWN:$CRIT_DOWN"
exit 0
