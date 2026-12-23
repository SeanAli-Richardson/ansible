#!/usr/bin/env bash
# openbao-backup.sh — automated OpenBao backup: cluster snapshot + seal snapshot.
#
# Run from the bastion (or a backup server) on a daily cron. All OpenBao API
# work happens via `docker exec` on each host — the bastion never touches 8200
# directly, and no unseal material ever moves.
#
# What is a snapshot here? `bao operator raft snapshot save` archives the
# whole Raft cluster state (every secret, policy, token, mount). For the 5-node
# cluster it is the complete backup; for the single-node seal it likewise is
# its complete state. The payload is ENCRYPTED with the cluster's barrier key,
# which is itself held by the unseal material — so a snapshot sitting on a
# backup server is useless without the Shamir shares / transit key. Keep this
# backup OFF the cluster and away from the share storage (README: threat model).
#
# Env (all optional; defaults match this repo's production layout):
#   BAO_HOSTS_FILE       host inventory        (default: ../hosts)
#   BAO_TARGET           off-box backup root   (default: /mnt/backups/openbao)
#   BAO_LOCAL_MODE=1     run docker cmds in-process (single-host test cluster)
#   BAO_SSH_USER         ssh user on each host (default: root)
#   BAO_SSH_OPTS         extra ssh opts        (default: -o BatchMode=yes)
#   BAO_CLUSTER_TOKEN_FILE  0600 file on the RUNNING machine holding the cluster
#                          root token (copy from Bitwarden before the run, delete
#                          after — the operator's own working token). The token
#                          appears transiently in the process list on each host
#                          during the docker exec.
#   BAO_SEAL_INIT_JSON      path to seal-init.json on the SEAL host; the seal
#                          root token is extracted from it at run time. Default
#                          search: /opt/openbao-ha/bao-seal/seal-init.json
#                          (Ansible init), then /root/seal-init.json (manual
#                          runbook).
#   BAO_GPG_RECIPIENT    GPG-encrypt the .bao files after copy (defense in depth)
#   BAO_CLUSTER_RETENTION_DAYS  default 35
#   BAO_SEAL_RETENTION_DAYS     default 30
set -u

HOSTS_FILE="${BAO_HOSTS_FILE:-$(cd "$(dirname "$0")/.." && pwd)/hosts}"
TARGET="${BAO_TARGET:-/mnt/backups/openbao}"
LOCAL_MODE="${BAO_LOCAL_MODE:-0}"
SSH_USER="${BAO_SSH_USER:-root}"
SSH_OPTS="${BAO_SSH_OPTS:--o BatchMode=yes}"
GPG_RECIPIENT="${BAO_GPG_RECIPIENT:-}"
CLUSTER_RETENTION_DAYS="${BAO_CLUSTER_RETENTION_DAYS:-35}"
SEAL_RETENTION_DAYS="${BAO_SEAL_RETENTION_DAYS:-30}"
SEAL_INIT_JSON="${BAO_SEAL_INIT_JSON:-}"

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
RUN_DIR=$(mktemp -d)
trap 'rm -rf "$RUN_DIR"' EXIT

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { log "FATAL: $*"; exit 1; }

CLUSTER_TOKEN_FILE="${BAO_CLUSTER_TOKEN_FILE:-/opt/openbao-ha/cluster-token}"
[ -r "$CLUSTER_TOKEN_FILE" ] || die "cluster root token not readable at $CLUSTER_TOKEN_FILE (copy it from Bitwarden here, 0600, delete after the run)"
CTOK=$(head -n1 "$CLUSTER_TOKEN_FILE" | tr -d '[:space:]')

[ -f "$HOSTS_FILE" ] || die "hosts file not found: $HOSTS_FILE"
command -v docker >/dev/null || [ "$LOCAL_MODE" = "1" ] || true
mkdir -p "$TARGET/cluster" "$TARGET/seal" "$TARGET/manifests"

run_on() { # $1=host, $2=shell snippet (executed on that host, or locally)
  if [ "$LOCAL_MODE" = "1" ]; then
    bash -c "$2"
  else
    ssh $SSH_OPTS "$SSH_USER@$1" "$2"
  fi
}

# --------------------------------------------------------------- leader find
# /v1/ha/status needs auth in current builds; `list-peers` (token) on any
# cluster node reports the whole membership incl. the leader.
LEADER=""; LHOST=""; LCONT=""
while IFS='|' read -r role node_id host container; do
  case "$role" in \#*|'') continue;; esac
  [ "$role" = "cluster" ] || continue
  [ -n "$LEADER" ] && continue
  leader_id=$(run_on "$host" "docker exec -e BAO_TOKEN='$CTOK' $container bao operator raft list-peers 2>/dev/null" 2>/dev/null \
              | awk '$3 == "leader" {print $1}' | head -1)
  [ -n "$leader_id" ] || continue
  while IFS='|' read -r _ nid h2 c2; do
    case "$_" in \#*|'') continue;; esac
    [ "$nid" = "$leader_id" ] && { LEADER="$leader_id"; LHOST="$h2"; LCONT="$c2"; }
  done < "$HOSTS_FILE"
done < "$HOSTS_FILE"
[ -n "$LEADER" ] || die "no active leader found — cluster degraded? (check nodes before backing up)"
log "leader: $LEADER on $LHOST"

# ------------------------------------------------------------- cluster snapshot
log "cluster snapshot from $LEADER ..."
run_on "$LHOST" "docker exec -e BAO_TOKEN='$CTOK' $LCONT bao operator raft snapshot save /tmp/openbao-snap.bao" \
  || die "cluster snapshot save failed on $LHOST (token valid? cluster healthy?)"
run_on "$LHOST" "docker cp $LCONT:/tmp/openbao-snap.bao -" > "$RUN_DIR/cluster.tar" 2>/dev/null \
  || die "cluster snapshot copy-out failed"
run_on "$LHOST" "docker exec $LCONT rm -f /tmp/openbao-snap.bao"
tar -xf "$RUN_DIR/cluster.tar" -C "$RUN_DIR" openbao-snap.bao 2>/dev/null \
  || tar -xf "$RUN_DIR/cluster.tar" -C "$RUN_DIR" 2>/dev/null
[ -s "$RUN_DIR/openbao-snap.bao" ] || die "cluster snapshot file empty after transfer"

CLUSTER_SNAP="$TARGET/cluster/openbao-cluster-$STAMP.bao"
cp "$RUN_DIR/openbao-snap.bao" "$CLUSTER_SNAP"
chmod 600 "$CLUSTER_SNAP"
[ -n "$GPG_RECIPIENT" ] && gpg --batch --yes --recipient "$GPG_RECIPIENT" --output "$CLUSTER_SNAP.gpg" --encrypt "$CLUSTER_SNAP" && rm -f "$CLUSTER_SNAP" && CLUSTER_SNAP="${CLUSTER_SNAP}.gpg"
log "cluster snapshot: $CLUSTER_SNAP ($(du -h "$CLUSTER_SNAP" | cut -f1))"

# --------------------------------------------------------------- seal snapshot
SEAL_LINE=$(grep '^seal|' "$HOSTS_FILE" | head -1)
[ -n "$SEAL_LINE" ] || die "no seal entry in $HOSTS_FILE"
IFS='|' read -r _ S_NODE S_HOST S_CONT <<< "$SEAL_LINE"
log "seal snapshot from $S_NODE ..."
if [ -z "$SEAL_INIT_JSON" ]; then
  SEAL_INIT_JSON=$(run_on "$S_HOST" "ls /opt/openbao-ha/bao-seal/seal-init.json /root/seal-init.json 2>/dev/null | head -1" 2>/dev/null)
fi
[ -n "$SEAL_INIT_JSON" ] || die "seal-init.json not found on $S_HOST (looked for /opt/openbao-ha/bao-seal/seal-init.json and /root/seal-init.json; set BAO_SEAL_INIT_JSON to override)"
run_on "$S_HOST" "docker exec -e BAO_TOKEN=\"\$(python3 -c \"import json;print(json.load(open('$SEAL_INIT_JSON'))['root_token'])\")\" $S_CONT bao operator raft snapshot save /tmp/openbao-snap.bao" \
  || die "seal snapshot save failed (is the seal unsealed and $SEAL_INIT_JSON readable on $S_HOST?)"
run_on "$S_HOST" "docker cp $S_CONT:/tmp/openbao-snap.bao -" > "$RUN_DIR/seal.tar" 2>/dev/null \
  || die "seal snapshot copy-out failed"
run_on "$S_HOST" "docker exec $S_CONT rm -f /tmp/openbao-snap.bao"
tar -xf "$RUN_DIR/seal.tar" -C "$RUN_DIR" 2>/dev/null
[ -s "$RUN_DIR/openbao-snap.bao" ] || die "seal snapshot file empty after transfer"

SEAL_SNAP="$TARGET/seal/openbao-seal-$STAMP.bao"
cp "$RUN_DIR/openbao-snap.bao" "$SEAL_SNAP"
chmod 600 "$SEAL_SNAP"
[ -n "$GPG_RECIPIENT" ] && gpg --batch --yes --recipient "$GPG_RECIPIENT" --output "$SEAL_SNAP.gpg" --encrypt "$SEAL_SNAP" && rm -f "$SEAL_SNAP" && SEAL_SNAP="${SEAL_SNAP}.gpg"
log "seal snapshot: $SEAL_SNAP ($(du -h "$SEAL_SNAP" | cut -f1))"

# --------------------------------------------------------------- manifest + prune
MANIFEST="$TARGET/manifests/openbao-manifest-$STAMP.txt"
{
  echo "# OpenBao backup manifest $STAMP"
  echo "cluster: $CLUSTER_SNAP"
  echo "seal:    $SEAL_SNAP"
  sha256sum "$CLUSTER_SNAP" "$SEAL_SNAP" | sed 's|  |  sha256=|'
} > "$MANIFEST"
log "manifest: $MANIFEST"

prune() { # $1=dir $2=pattern $3=max_age_days
  find "$1" -name "$2" -type f -mtime +"$3" -print -delete | sed 's/^/pruned: /' | sed 's/^/['"$(date -u +%H:%M:%S)"'] /'
}
prune "$TARGET/cluster" "openbao-cluster-*.bao*" "$CLUSTER_RETENTION_DAYS"
prune "$TARGET/seal"    "openbao-seal-*.bao*"    "$SEAL_RETENTION_DAYS"
prune "$TARGET/manifests" "openbao-manifest-*.txt" "$CLUSTER_RETENTION_DAYS"

log "backup complete (cluster: $STAMP, seal: $STAMP)"
