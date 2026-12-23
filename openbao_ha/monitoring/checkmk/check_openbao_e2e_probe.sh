#!/usr/bin/env bash
# check_openbao_e2e_probe.sh — the end-to-end synthetic: DNS → VIP → FortiADC
# pool → TLS (cert+SAN) → API auth → real secret read.
# DEPLOY ON A VAPP IN THE APP VLAN (the same path real applications use) —
# this is the check that catches every front-door mistake, including a cert
# that lacks the VIP SAN. Runs every minute; ~1s per probe.
set -u

CA="${BAO_CA:-/opt/openbao-probe/ca.crt}"
TOKEN_FILE="${BAO_PROBE_TOKEN_FILE:-/opt/openbao-probe/probe-token}"   # 0600
VIP="${BAO_VIP:-openbao.richardson.ca}"
PROBE_PATH="${BAO_PROBE_PATH:-probe/data/monitoring}"   # API path of the probe secret (KV v2: .../data/<key>)
PROBE_KEY="${BAO_PROBE_KEY:-check}"
PROBE_EXPECT="${BAO_PROBE_EXPECT:-openbao-e2e-ok}"

[ -r "$CA" ] || { echo "UNKNOWN - probe CA not readable at $CA"; exit 3; }
[ -r "$TOKEN_FILE" ] || { echo "UNKNOWN - probe token not readable at $TOKEN_FILE"; exit 3; }
TOKEN=$(head -n1 "$TOKEN_FILE" | tr -d '[:space:]')

start=$(date +%s%N)

# 1. DNS
ip=$(getent hosts "$VIP" 2>/dev/null | awk '{print $1}' | head -1)
[ -z "$ip" ] && { echo "CRIT - e2e: DNS resolution of $VIP failed (front-door: DNS layer)"; exit 2; }

# 2. Front door + TLS + SAN
code=$(curl -sS --cacert "$CA" -o /dev/null -w '%{http_code}' --max-time 5 "https://${VIP}:8200/v1/sys/health" 2>/dev/null) \
  || { echo "CRIT - e2e: VIP $VIP:8200 unreachable/TLS failure (front-door: FortiADC/pool/cert)"; exit 2; }
[ "$code" = "503" ] && { echo "CRIT - e2e: VIP reachable but cluster sealed/standby-only (sys/health=$code)"; exit 2; }

# 3. Real secret read through the VIP
val=$(curl -sSL --cacert "$CA" -H "X-Vault-Token: $TOKEN" --max-time 5 \
        "https://${VIP}:8200/v1/${PROBE_PATH}" 2>/dev/null \
        | python3 -c "import json,sys
try:
    d=json.load(sys.stdin)
    data=d.get('data',d)
    print(data.get('data',data).get('$PROBE_KEY',''))
except Exception:
    print('')")
end=$(date +%s%N)
ms=$(( (end - start) / 1000000 ))

if [ "$val" = "$PROBE_EXPECT" ]; then
  echo "OK - e2e: secret read via $VIP → $PROBE_PATH/$PROBE_KEY=$val ($ms ms)"
  echo " | openbao_e2e_ms=$ms;0:250"
  exit 0
fi
echo "CRIT - e2e: secret read failed or mismatch via $VIP (got '${val:-<empty>}', expected '$PROBE_EXPECT') — check pool state, probe token, and $PROBE_PATH in the cluster"
exit 2
