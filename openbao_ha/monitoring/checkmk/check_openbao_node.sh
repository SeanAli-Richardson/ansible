#!/usr/bin/env bash
# check_openbao_node.sh — per-VM local check (run by the CheckMK agent on each
# OpenBao host). Checks: container running, node sealed state, local cert
# expiry, data-disk usage. On the seal host it checks the seal container too.
set -u

CA="${BAO_CA:-/opt/openbao-ha/monitoring/openbao-ca.crt}"
NODE_DIR="${BAO_NODE_DIR:-}"          # e.g. /opt/openbao-ha/bao-01 (empty on seal host)
CERT_WARN_DAYS="${BAO_CERT_WARN_DAYS:-30}"
CERT_CRIT_DAYS="${BAO_CERT_CRIT_DAYS:-7}"

[ -r "$CA" ] || { echo "UNKNOWN - CA bundle not readable at $CA"; exit 3; }

crit=""; warn=""; ok=""

# --- containers (names: openbao on node hosts, openbao + openbao-seal on the seal host) ---
names="openbao"
[ -d /opt/openbao-ha/bao-seal ] && names="openbao-seal"
[ -n "$NODE_DIR" ] && [ -d "$NODE_DIR" ] && names="openbao"
for c in $names; do
  if ! docker ps -q --filter "name=^${c}\$" 2>/dev/null | grep -q .; then
    crit="$crit $c(container down)"
  fi
done

# --- health endpoints: cluster node and/or seal ---
check_ep() { # $1=host:port $2=label
  local ep="$1" label="$2" json
  json=$(curl -sS --cacert "$CA" --max-time 5 "https://${ep}/v1/sys/health" 2>/dev/null) || \
    { warn="$warn $label(endpoint unreachable)"; return; }
  local sealed standby
  sealed=$(printf '%s' "$json" | grep -oE '"sealed"[[:space:]]*:[[:space:]]*(true|false)' | head -1 | sed -E 's/.*:[[:space:]]*//')
  standby=$(printf '%s' "$json" | grep -oE '"standby"[[:space:]]*:[[:space:]]*(true|false)' | head -1 | sed -E 's/.*:[[:space:]]*//')
  case "$standby" in
    false) mode="active" ;;
    true)  mode="standby" ;;
    *)     mode="" ;;
  esac
  if [ "$sealed" = "true" ]; then
    crit="$crit $label(sealed — ${label/seal/seal: unseal with 3 shares} required)"
  else
    ok="$ok $label=${mode:-unsealed}"
  fi
}
if [ -n "$NODE_DIR" ]; then
  check_ep "127.0.0.1:8200" "node"
fi
[ -d /opt/openbao-ha/bao-seal ] && check_ep "127.0.0.1:8210" "seal"

# --- local cert expiry (the node's own cert; ca.crt is the CA, not a server cert) ---
for f in ${NODE_DIR:-/opt/openbao-ha/bao-seal}/config/bao-*.crt; do
  [ -f "$f" ] || continue
  exp=$(openssl x509 -in "$f" -noout -enddate 2>/dev/null | cut -d= -f2) || continue
  exp_s=$(date -d "$exp" +%s 2>/dev/null) || continue
  days=$(( (exp_s - $(date +%s)) / 86400 ))
  base=$(basename "$f")
  if [ "$days" -lt "$CERT_CRIT_DAYS" ]; then crit="$crit $base(expires in ${days}d — rotate NOW)"
  elif [ "$days" -lt "$CERT_WARN_DAYS" ]; then warn="$warn $base(expires in ${days}d)"
  fi
done

# --- data disk usage ---
data_dir="/opt/openbao-ha/$( [ -n "$NODE_DIR" ] && basename "$NODE_DIR" || echo bao-seal)/data"
[ -d "$data_dir" ] || data_dir="/opt/openbao-ha/bao-seal/data"
use=$(df --output=pcent "$data_dir" 2>/dev/null | tail -1 | tr -dc '0-9')
if [ -n "$use" ]; then
  [ "$use" -ge 90 ] && crit="$crit disk(${use}% used on data dir)"
  [ "$use" -ge 80 ] && [ "$use" -lt 90 ] && warn="$warn disk(${use}% used on data dir)"
fi

if [ -n "$crit" ]; then echo "CRIT - openbao node:$crit$ok"; exit 2; fi
if [ -n "$warn" ]; then echo "WARN - openbao node:$warn$ok"; exit 1; fi
echo "OK - openbao node:$ok"
exit 0
