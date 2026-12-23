#!/usr/bin/env bash
# check_openbao_cluster.sh — central OpenBao cluster health check.
# Run from the bastion/ops VM that can reach all node FQDNs, the seal node,
# and the VIP. One-line output + CheckMK exit codes (0 OK, 1 WARN, 2 CRIT,
# 3 UNKNOWN) + perfdata.
set -u

CA="${BAO_CA:-/opt/openbao-ha/monitoring/openbao-ca.crt}"
NODES="${BAO_NODES:-ca-wpg-openbao-01.richardson.ca ca-wpg-openbao-02.richardson.ca ca-wpg-openbao-03.richardson.ca ca-wpg-openbao-04.richardson.ca ca-wpg-openbao-05.richardson.ca}"
SEAL="${BAO_SEAL:-ca-wpg-openbao-01.richardson.ca}"
SEAL_PORT="${BAO_SEAL_PORT:-8210}"
VIP="${BAO_VIP:-openbao.richardson.ca}"
QUORUM="${BAO_QUORUM:-3}"
CERT_WARN_DAYS="${BAO_CERT_WARN_DAYS:-30}"
CERT_CRIT_DAYS="${BAO_CERT_CRIT_DAYS:-7}"

[ -r "$CA" ] || { echo "UNKNOWN - CA bundle not readable at $CA"; exit 3; }

health() { curl -sS --cacert "$CA" --max-time 5 "https://$1:$2/v1/sys/health" 2>/dev/null; }
jbool()  { printf '%s' "$1" | grep -oE "\"$2\"[[:space:]]*:[[:space:]]*(true|false)" | head -1 | sed -E 's/.*:[[:space:]]*//'; }
jstr()   { printf '%s' "$1" | grep -oE "\"$2\"[[:space:]]*:[[:space:]]*\"[a-z]*\"" | head -1 | sed -E 's/.*: *"([a-z]+)"$/\1/'; }

crit=""; warn=""; healthy=0; leader=""
node_count=0
for n in $NODES; do
  node_count=$((node_count+1))
  json=$(health "$n" 8200) || { crit="$crit $n(unreachable)"; continue; }
  sealed=$(jbool "$json" sealed)
  standby=$(jbool "$json" standby)
  if [ "$sealed" = "true" ]; then
    crit="$crit $n(sealed)"
  else
    healthy=$((healthy+1))
    # OpenBao's /v1/sys/health has no ha_mode; the active node is the
    # unsealed one with standby=false
    [ "$standby" = "false" ] && leader="$n"
  fi
done

# --- seal node (root of trust for auto-unseal) ---
sealjson=$(health "$SEAL" "$SEAL_PORT")
if [ -z "$sealjson" ]; then
  warn="$warn seal($SEAL unreachable — cluster nodes cannot auto-unseal on restart)"
elif [ "$(jbool "$sealjson" sealed)" = "true" ]; then
  crit="$crit seal($SEAL sealed — unseal with 3 Shamir shares before ANY cluster node restarts)"
fi

# --- VIP / front door ---
vipjson=$(health "$VIP" 8200)
if [ -z "$vipjson" ]; then
  crit="$crit VIP($VIP unreachable — front-door failure: DNS/FortiADC/pool)"
fi

# --- certificate expiry (worst-case node) ---
now=$(date +%s); worst_days=9999; worst_cert=""; cert_checked=0
for n in $NODES; do
  exp=$(echo | openssl s_client -connect "$n:8200" -servername "$n" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
  [ -z "$exp" ] && continue
  exp_s=$(date -d "$exp" +%s 2>/dev/null) || continue
  cert_checked=1
  days=$(( (exp_s - now) / 86400 ))
  if [ "$days" -lt "$worst_days" ]; then worst_days=$days; worst_cert="$n"; fi
done
if [ "$cert_checked" -eq 0 ]; then
  warn="$warn certs(could not verify certificate expiry on any node — check openssl on this host)"
elif [ "$worst_days" -lt "$CERT_CRIT_DAYS" ]; then
  crit="$crit certs($worst_cert expires in ${worst_days}d — rotate NOW, see README cert rotation)"
elif [ "$worst_days" -lt "$CERT_WARN_DAYS" ]; then
  warn="$warn certs($worst_cert expires in ${worst_days}d — schedule rotation)"
fi

# --- verdict ---
if [ -n "$crit" ]; then
  echo "CRIT - OpenBao cluster:$crit (healthy $healthy/$node_count, quorum $QUORUM, leader ${leader:-none})"
  exit 2
fi
if [ -n "$warn" ]; then
  echo "WARN - OpenBao cluster:$warn (healthy $healthy/$node_count, quorum $QUORUM, leader ${leader:-none})"
  exit 1
fi
[ -z "$leader" ] && { echo "WARN - OpenBao cluster: no active leader yet (healthy $healthy/$node_count — election in progress?)"; exit 1; }
echo "OK - OpenBao cluster: $healthy/$node_count healthy, leader $leader, seal $SEAL unsealed, VIP $VIP reachable, worst cert ${worst_days}d"
echo " | openbao_healthy_nodes=$healthy;0:$QUORUM openbao_leader=1 openbao_seal_up=1"
exit 0
