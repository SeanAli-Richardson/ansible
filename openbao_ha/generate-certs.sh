#!/usr/bin/env bash
# Generate the CA + server certs for the OpenBao HA cluster.
#
# Parameterized so it can run standalone (defaults below) or be driven by the
# Ansible project (ansible/roles/openbao_pki), which passes these via env:
#   BAO_OUT         output dir             (default: ./certs next to this script)
#   BAO_VIP_FQDN    FortiADC VIP name      (default: openbao.richardson.ca)
#   BAO_VIP_IP      FortiADC VIP IP        (optional — adds an IP SAN when set;
#                                          the VIP IP is TBD until assigned on the
#                                          FortiADC. Clients connect to the VIP by
#                                          NAME, so the FQDN SAN is what matters.)
#   BAO_NODE_FQDNS  space-separated node FQDNs IN ORDER bao-01..bao-05
#   BAO_SEAL_FQDN   seal node FQDN         (default: ca-wpg-openbao-01.richardson.ca)
#   BAO_CA_DAYS     CA validity in days    (default: 3650)
#   BAO_CERT_DAYS   server cert validity  (default: 825)
#
# Produces: ca.crt, bao-01..bao-05.{crt,key}, bao-seal.{crt,key}.
# Regenerate only on PKI rotation, or when the node FQDNs / VIP change.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${BAO_OUT:-$SCRIPT_DIR/certs}"
VIP_FQDN="${BAO_VIP_FQDN:-openbao.richardson.ca}"
VIP_IP="${BAO_VIP_IP:-}"
SEAL_FQDN="${BAO_SEAL_FQDN:-ca-wpg-openbao-01.richardson.ca}"
NODE_FQDNS="${BAO_NODE_FQDNS:-ca-wpg-openbao-01.richardson.ca ca-wpg-openbao-02.richardson.ca ca-wpg-openbao-03.richardson.ca ca-wpg-openbao-04.richardson.ca ca-wpg-openbao-05.richardson.ca}"
CA_DAYS="${BAO_CA_DAYS:-3650}"
CERT_DAYS="${BAO_CERT_DAYS:-825}"

mkdir -p "$OUT"

# Shared SAN suffix: VIP FQDN + (optional VIP IP) + loopback + localhost.
# Clients TLS-verify against the VIP name (L4 pass-through); the VIP IP SAN is
# only needed if anyone connects to the VIP by IP.
common="DNS:${VIP_FQDN}"
[ -n "$VIP_IP" ] && common="${common},IP:${VIP_IP}"
common="${common},IP:127.0.0.1,DNS:localhost"

# Position-map the FQDN list onto fixed cert names bao-01..bao-0N (bao-01 = the
# first FQDN, etc.). The list must be in node order.
declare -A SANS=()
i=1
for fqdn in $NODE_FQDNS; do
  SANS["bao-$(printf '%02d' "$i")"]="DNS:${fqdn},${common}"
  i=$((i+1))
done
SANS["bao-seal"]="DNS:${SEAL_FQDN},${common}"

[ -n "$VIP_IP" ] || echo "note: BAO_VIP_IP is empty -> no VIP IP SAN on the certs (VIP IP TBD)."

# CA
openssl ecparam -name prime256v1 -genkey -noout -out "$OUT/ca.key"
openssl req -x509 -new -key "$OUT/ca.key" -sha256 -days "$CA_DAYS" \
  -subj "/CN=OpenBao-HA-CA" -out "$OUT/ca.crt"

for name in "${!SANS[@]}"; do
  cn="$(echo "${SANS[$name]}" | cut -d, -f1 | sed 's/^DNS://')"
  openssl ecparam -name prime256v1 -genkey -noout -out "$OUT/$name.key"
  openssl req -new -key "$OUT/$name.key" -subj "/CN=$cn" -out "$OUT/$name.csr"
  openssl x509 -req -in "$OUT/$name.csr" -CA "$OUT/ca.crt" -CAkey "$OUT/ca.key" -CAcreateserial \
    -days "$CERT_DAYS" -sha256 -extfile <(echo "subjectAltName=${SANS[$name]}") -out "$OUT/$name.crt"
  rm -f "$OUT/$name.csr"
  echo "generated $name (SAN: ${SANS[$name]})"
done
