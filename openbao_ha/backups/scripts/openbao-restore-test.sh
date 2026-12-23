#!/usr/bin/env bash
# openbao-restore-test.sh — the automated restore drill (run monthly).
#
# Proves, end to end, that the backup artifacts actually restore:
#   Phase 1  CLUSTER SNAPSHOT ROUND-TRIP — snapshot → delete a probe secret →
#            restore on the leader → secret is back on every node. Exercises
#            the exact artifact openbao-backup.sh produces.
#   Phase 2  NODE REBUILD — remove a voter, wipe its data dir, restart: the
#            node auto-unseals and resyncs from the cluster. This is the
#            "one host died, ESXi lost the disk" recovery, automated.
#   Phase 3  SEAL RESTORE — stop the seal, move its data dir aside, boot a
#            fresh seal node, load the seal snapshot with -force, unseal with
#            the ORIGINAL Shamir shares, and prove the transit key round-trips.
#            On failure it rolls the seal back to its pre-drill data dir.
#
# SAFETY GATE: this script DEGRADES the cluster (a node down during phase 2,
# the seal down during phase 3). It only runs when BAO_MW=1 is explicitly
# exported — that export is the maintenance-window acknowledgement.
#
# Env (defaults match this repo's production layout):
#   BAO_HOSTS_FILE          inventory (default: ../hosts)
#   BAO_TARGET              backup root (default: /mnt/backups/openbao)
#   BAO_LOCAL_MODE=1        single-host test cluster
#   BAO_SSH_USER / BAO_SSH_OPTS
#   BAO_NODE_DIR_PREFIX     host data-dir prefix (default: /opt/openbao-ha)
#   BAO_SEAL_INIT_JSON      seal-init.json on the seal host (source of the seal
#                          root token). Default search:
#                          /opt/openbao-ha/bao-seal/seal-init.json (Ansible init),
#                          then /root/seal-init.json (manual runbook).
#   BAO_SEAL_SHARES_DIR     dir with the original seal Shamir shares (share-*.key, 0600)
#                          (shares appear transiently in the process list on the
#                          seal host during unseal — run from an internal bastion)
#   BAO_DRILL_REPORTS       report dir (default: $BAO_TARGET/drill/reports)
set -u

HOSTS_FILE="${BAO_HOSTS_FILE:-$(cd "$(dirname "$0")/.." && pwd)/hosts}"
TARGET="${BAO_TARGET:-/mnt/backups/openbao}"
LOCAL_MODE="${BAO_LOCAL_MODE:-0}"
SSH_USER="${BAO_SSH_USER:-root}"
SSH_OPTS="${BAO_SSH_OPTS:--o BatchMode=yes}"
NODE_PREFIX="${BAO_NODE_DIR_PREFIX:-/opt/openbao-ha}"
SEAL_INIT_JSON="${BAO_SEAL_INIT_JSON:-}"
SEAL_SHARES_DIR="${BAO_SEAL_SHARES_DIR:-/opt/openbao-ha/bao-seal/shares}"
REPORTS="${BAO_DRILL_REPORTS:-$TARGET/drill/reports}"
CLUSTER_TOKEN_FILE="${BAO_CLUSTER_TOKEN_FILE:-/opt/openbao-ha/cluster-token}"

[ "${BAO_MW:-0}" = "1" ] || { echo "REFUSED: set BAO_MW=1 to acknowledge the maintenance window (this drill degrades the cluster)." >&2; exit 2; }
[ -r "$CLUSTER_TOKEN_FILE" ] || { echo "FATAL: cluster root token not readable at $CLUSTER_TOKEN_FILE (stage it here from Bitwarden, 0600, delete after)" >&2; exit 1; }
CTOK=$(head -n1 "$CLUSTER_TOKEN_FILE" | tr -d '[:space:]')
[ -f "$HOSTS_FILE" ] || { echo "FATAL: hosts file not found: $HOSTS_FILE" >&2; exit 1; }
command -v python3 >/dev/null || { echo "FATAL: python3 required" >&2; exit 1; }

mkdir -p "$REPORTS"
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
RUN_DIR=$(mktemp -d); trap 'rm -rf "$RUN_DIR"' EXIT
RESULT="PASS"; STEPS="$RUN_DIR/steps.log"
touch "$STEPS"

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$STEPS"; }
step() { printf -- '- %s\n' "$*" >> "$STEPS"; log "$*"; }
fail() { printf '!! %s\n' "$*" >> "$STEPS"; log "!! $*"; RESULT="FAIL"; }

run_on() { # $1=host, $2=shell snippet
  if [ "$LOCAL_MODE" = "1" ]; then bash -c "$2"; else ssh $SSH_OPTS "$SSH_USER@$1" "$2"; fi
}
cexec()  { # $1=container $2...=bao args (container-internal, token from env_file)
  docker exec "$1" "$@"
}
sexec()  { # $1=container $2...=bao args (seal: root token from seal-init.json, on $S_HOST)
  run_on "$S_HOST" "docker exec -e BAO_TOKEN=\"\$(python3 -c \"import json;print(json.load(open('$SEAL_INIT_JSON'))['root_token'])\")\" $1 bao $2"
}

# ------------------------------------------------------------ inventory + preflight
declare -a C_NODES C_HOSTS C_CONTS
while IFS='|' read -r role node_id host container; do
  case "$role" in \#*|'') continue;; esac
  case "$role" in
    cluster) C_NODES+=("$node_id"); C_HOSTS+=("$host"); C_CONTS+=("$container");;
    seal)   S_NODE="$node_id"; S_HOST="$host"; S_CONT="$container";;
  esac
done < "$HOSTS_FILE"
[ -n "${S_NODE:-}" ] || { echo "FATAL: no seal entry in hosts file" >&2; exit 1; }
[ -n "$SEAL_INIT_JSON" ] || SEAL_INIT_JSON=$(run_on "$S_HOST" "ls /opt/openbao-ha/bao-seal/seal-init.json /root/seal-init.json 2>/dev/null | head -1" 2>/dev/null)
[ -n "$SEAL_INIT_JSON" ] || { echo "FATAL: seal-init.json not found on $S_HOST (looked for /opt/openbao-ha/bao-seal/seal-init.json and /root/seal-init.json; set BAO_SEAL_INIT_JSON)" >&2; exit 1; }

LEADER=""
leader_id=$(run_on "${C_HOSTS[0]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[0]} bao operator raft list-peers 2>/dev/null" 2>/dev/null \
            | awk '$3 == "leader" {print $1}' | head -1)
[ -n "$leader_id" ] || { echo "FATAL: could not determine leader via list-peers — abort drill" >&2; exit 1; }
for i in "${!C_NODES[@]}"; do
  [ "${C_NODES[$i]}" = "$leader_id" ] && { LEADER="$leader_id"; L_I=$i; }
done
[ -n "$LEADER" ] || { echo "FATAL: leader $leader_id not in host inventory — abort drill" >&2; exit 1; }

healthy=0
for i in "${!C_NODES[@]}"; do
  st=$(run_on "${C_HOSTS[$i]}" "docker exec ${C_CONTS[$i]} bao status -format=json 2>/dev/null" 2>/dev/null \
       | grep -oE '"sealed":\s*(true|false)' | head -1)
  [ "$st" = '"sealed": false' ] && healthy=$((healthy+1))
done
log "preflight: leader=$LEADER healthy_nodes=$healthy/${#C_NODES[@]}"
[ "$healthy" -ge 4 ] || { echo "FATAL: only $healthy/${#C_NODES[@]} nodes healthy — abort drill (need >=4)" >&2; exit 1; }

seal_st=$(sexec "$S_CONT" "status -format=json" 2>/dev/null | grep -oE '"sealed":\s*(true|false)' | head -1)
[ "$seal_st" = '"sealed": false' ] || { echo "FATAL: seal is sealed or unreachable — abort drill" >&2; exit 1; }

# ensure the probe/ KV v2 engine exists (drill + e2e probe share it)
if ! run_on "${C_HOSTS[0]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[0]} bao secrets list 2>/dev/null" 2>/dev/null | grep -q '^probe/'; then
  run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao secrets enable -path=probe/ -version=2 kv" >/dev/null 2>&1 \
    || fail "preflight: could not enable probe/ KV engine"
  step "preflight: enabled probe/ KV v2 engine"
fi

# phase 2 target: last non-leader node
T_I=""
for i in "${!C_NODES[@]}"; do [ "${C_NODES[$i]}" != "$LEADER" ] && T_I=$i; done
[ -n "$T_I" ] || { echo "FATAL: no non-leader node to drill" >&2; exit 1; }
T_NODE="${C_NODES[$T_I]}"; T_HOST="${C_HOSTS[$T_I]}"; T_CONT="${C_CONTS[$T_I]}"
log "drill targets: node-rebuild=$T_NODE (on $T_HOST), seal=$S_NODE"

wait_unsealed() { # $1=host $2=container $3=secs
  local n=0
  while [ "$n" -lt "$3" ]; do
    st=$(run_on "$1" "docker exec $2 bao status -format=json 2>/dev/null" 2>/dev/null | grep -oE '"sealed":\s*(true|false)' | head -1)
    [ "$st" = '"sealed": false' ] && return 0
    sleep 5; n=$((n+5))
  done
  return 1
}

# ===================================================================
log "=== PHASE 1: cluster snapshot round-trip ==="
# ===================================================================
MARKER=$(date -u +%s)
step "P1: seed probe secret (marker=$MARKER)"
run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao kv put -mount=probe drill marker=$MARKER" >/dev/null || fail "P1: kv put probe/drill failed"

step "P1: take cluster snapshot (this file doubles as today's cluster backup)"
run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao operator raft snapshot save /tmp/openbao-snap.bao" >/dev/null 2>&1 \
  || fail "P1: snapshot save failed"
run_on "${C_HOSTS[$L_I]}" "docker cp ${C_CONTS[$L_I]}:/tmp/openbao-snap.bao -" > "$RUN_DIR/drill.tar" 2>/dev/null
run_on "${C_HOSTS[$L_I]}" "docker exec ${C_CONTS[$L_I]} rm -f /tmp/openbao-snap.bao"
tar -xf "$RUN_DIR/drill.tar" -C "$RUN_DIR" 2>/dev/null
[ -s "$RUN_DIR/openbao-snap.bao" ] || fail "P1: snapshot file empty"
if [ -s "$RUN_DIR/openbao-snap.bao" ]; then
  cp "$RUN_DIR/openbao-snap.bao" "$TARGET/cluster/openbao-cluster-drill-$STAMP.bao"
  chmod 600 "$TARGET/cluster/openbao-cluster-drill-$STAMP.bao"
  step "P1: snapshot stored: cluster/openbao-cluster-drill-$STAMP.bao"
fi

step "P1: delete probe secret (all versions)"
run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao kv metadata delete -mount=probe drill" >/dev/null || fail "P1: kv metadata delete failed"
run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao kv get -mount=probe drill 2>&1" | grep -q "No value found" \
  && step "P1: confirmed probe secret is gone" || fail "P1: probe secret still present after delete"

step "P1: restore snapshot on leader"
run_on "${C_HOSTS[$L_I]}" "docker cp $RUN_DIR/openbao-snap.bao ${C_CONTS[$L_I]}:/tmp/openbao-drill-snap.bao" 2>/dev/null
run_on "${C_HOSTS[$L_I]}" "docker exec -u 0 ${C_CONTS[$L_I]} chown 100:1000 /tmp/openbao-drill-snap.bao 2>/dev/null"
run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao operator raft snapshot restore /tmp/openbao-drill-snap.bao" >/dev/null 2>&1 \
  || fail "P1: snapshot restore failed"
run_on "${C_HOSTS[$L_I]}" "docker exec -u 0 ${C_CONTS[$L_I]} rm -f /tmp/openbao-drill-snap.bao"

step "P1: verify probe secret back on all nodes"
p1ok=1
for i in "${!C_NODES[@]}"; do
  v=$(run_on "${C_HOSTS[$i]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$i]} bao kv get -mount=probe -field=marker drill 2>/dev/null" | tail -1)
  if [ "$v" != "$MARKER" ]; then p1ok=0; fail "P1: node ${C_NODES[$i]} missing restored secret (got '${v:-<none>}')"; fi
done
[ "$p1ok" = "1" ] && step "P1: PASS — secret restored on all ${#C_NODES[@]} nodes"

# ===================================================================
log "=== PHASE 2: node rebuild ($T_NODE) ==="
# ===================================================================
step "P2: remove $T_NODE from raft membership"
run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao operator raft remove-peer $T_NODE" >/dev/null 2>&1 || fail "P2: remove-peer failed"

step "P2: stop container, wipe data dir, restart"
run_on "$T_HOST" "docker stop $T_CONT" >/dev/null 2>&1 || fail "P2: docker stop $T_CONT failed"
run_on "$T_HOST" "rm -rf $NODE_PREFIX/$T_NODE/data && mkdir -p $NODE_PREFIX/$T_NODE/data && chown -R 100:1000 $NODE_PREFIX/$T_NODE/data" \
  || fail "P2: data-dir wipe failed"
run_on "$T_HOST" "docker start $T_CONT" >/dev/null 2>&1 || fail "P2: docker start $T_CONT failed"

step "P2: wait for auto-unseal + resync (up to 5 min)"
if wait_unsealed "$T_HOST" "$T_CONT" 300; then
  step "P2: $T_NODE unsealed"
else
  fail "P2: $T_NODE did not unseal within 300s"
fi

step "P2: verify $T_NODE is a voter and can read secrets (raft config updates propagate async — poll up to 90s)"
voter=""
for attempt in $(seq 1 18); do
  peers=$(run_on "${C_HOSTS[$L_I]}" "docker exec -e BAO_TOKEN=$CTOK ${C_CONTS[$L_I]} bao operator raft list-peers 2>/dev/null")
  echo "$peers" | grep -E "^$T_NODE\b" | grep -q "true" && { voter=1; break; }
  sleep 5
done
[ -n "$voter" ] && step "P2: $T_NODE rejoined as voter" || fail "P2: $T_NODE not a voter after 90s ($(echo "$peers" | tr '\n' ' '))"
v=$(run_on "$T_HOST" "docker exec -e BAO_TOKEN=$CTOK $T_CONT bao kv get -mount=probe -field=marker drill 2>/dev/null" | tail -1)
[ "$v" = "$MARKER" ] && step "P2: PASS — $T_NODE rebuilt and reading cluster data" || fail "P2: $T_NODE cannot read probe secret (got '${v:-<none>}')"

# ===================================================================
log "=== PHASE 3: seal restore ($S_NODE) ==="
# ===================================================================
SEAL_DIR="$NODE_PREFIX/$S_NODE/data"
PRE_DRILL="$SEAL_DIR.pre-drill-$STAMP"
step "P3: stop seal, move data dir aside ($PRE_DRILL)"
run_on "$S_HOST" "docker stop $S_CONT" >/dev/null 2>&1 || fail "P3: docker stop $S_CONT failed"
run_on "$S_HOST" "mv $SEAL_DIR $PRE_DRILL" || fail "P3: could not move seal data dir aside"

step "P3: boot fresh seal node, init with throwaway keys, unseal"
run_on "$S_HOST" "mkdir -p $SEAL_DIR && chown -R 100:1000 $SEAL_DIR && docker start $S_CONT" >/dev/null 2>&1 \
  || fail "P3: fresh seal boot failed"
n=0; while [ $n -lt 60 ]; do
  run_on "$S_HOST" "docker exec -e BAO_TOKEN=x $S_CONT bao status -format=json 2>/dev/null" | grep -q '"initialized"' && break
  sleep 2; n=$((n+2))
done
INIT_JSON=$(run_on "$S_HOST" "docker exec $S_CONT bao operator init -key-shares=5 -key-threshold=3 -format=json 2>/dev/null") \
  || fail "P3: fresh seal init failed"
NEW_SHARES=$(echo "$INIT_JSON" | python3 -c "import json,sys; print(' '.join(json.load(sys.stdin)['unseal_keys_b64'][:3]))" 2>/dev/null)
[ -n "$NEW_SHARES" ] || fail "P3: could not parse fresh init keys"
unsealed=0
for s in $NEW_SHARES; do
  run_on "$S_HOST" "docker exec $S_CONT bao operator unseal $s >/dev/null 2>&1" && unsealed=$((unsealed+1))
done
[ "$unsealed" = "3" ] || fail "P3: fresh seal unseal failed ($unsealed/3 keys accepted)"
step "P3: fresh seal node initialized + unsealed (throwaway keys)"

step "P3: load original seal snapshot with -force"
NEWEST_SEAL_SNAP=$(ls -1t "$TARGET"/seal/openbao-seal-*.bao 2>/dev/null | head -1)
[ -n "$NEWEST_SEAL_SNAP" ] || fail "P3: no seal snapshot found under $TARGET/seal"
if [ "$LOCAL_MODE" = "1" ]; then
  run_on "$S_HOST" "docker cp '$NEWEST_SEAL_SNAP' $S_CONT:/tmp/openbao-seal-snap.bao" 2>/dev/null \
    || fail "P3: could not copy snapshot into seal container"
else
  scp $SSH_OPTS "$NEWEST_SEAL_SNAP" "$SSH_USER@$S_HOST:/tmp/openbao-seal-snap.bao" \
    || fail "P3: could not ship snapshot to $S_HOST"
  run_on "$S_HOST" "docker cp /tmp/openbao-seal-snap.bao $S_CONT:/tmp/openbao-seal-snap.bao" 2>/dev/null \
    || fail "P3: could not copy snapshot into seal container"
  run_on "$S_HOST" "rm -f /tmp/openbao-seal-snap.bao"
fi
# snapshot files arrive root-owned (docker cp); the server runs as uid 100
run_on "$S_HOST" "docker exec -u 0 $S_CONT chown 100:1000 /tmp/openbao-seal-snap.bao 2>/dev/null"
FRESH_ROOT=$(echo "$INIT_JSON" | python3 -c "import json,sys; print(json.load(sys.stdin).get('root_token',''))" 2>/dev/null)
[ -n "$FRESH_ROOT" ] || fail "P3: could not parse fresh root token"
run_on "$S_HOST" "docker exec -e BAO_TOKEN='$FRESH_ROOT' $S_CONT bao operator raft snapshot restore -force /tmp/openbao-seal-snap.bao" >/dev/null 2>&1 \
  || fail "P3: snapshot restore -force failed"
run_on "$S_HOST" "docker exec -u 0 $S_CONT rm -f /tmp/openbao-seal-snap.bao"

# shared rollback: keep the broken state (for forensics), restore the pre-drill dir
seal_rollback() {
  step "P3: ABORT PATH — rolling seal back to pre-drill data dir"
  run_on "$S_HOST" "docker stop $S_CONT >/dev/null 2>&1; \
    mv $SEAL_DIR $SEAL_DIR.failed-$STAMP 2>/dev/null; \
    mv $PRE_DRILL $SEAL_DIR && chown -R 100:1000 $SEAL_DIR" \
    || { fail "P3: rollback failed — MANUAL INTERVENTION on $S_HOST (broken state preserved at $SEAL_DIR.failed-$STAMP)"; return 1; }
  run_on "$S_HOST" "docker start $S_CONT >/dev/null 2>&1"
  sleep 5
  local n=0
  for share in "$SEAL_SHARES_DIR"/share-*.key; do
    [ -f "$share" ] || continue
    [ $n -ge 3 ] && break
    k=$(head -n1 "$share" | tr -d '[:space:]')
    run_on "$S_HOST" "docker exec $S_CONT bao operator unseal $k >/dev/null 2>&1" && n=$((n+1))
    st=$(run_on "$S_HOST" "docker exec $S_CONT bao status -format=json 2>/dev/null" 2>/dev/null | grep -oE '"sealed":\s*(true|false)' | head -1)
    [ "$st" = '"sealed": false' ] && break
  done
  st=$(run_on "$S_HOST" "docker exec $S_CONT bao status -format=json 2>/dev/null" 2>/dev/null | grep -oE '"sealed":\s*(true|false)' | head -1)
  if [ "$st" = '"sealed": false' ]; then
    step "P3: seal rolled back and unsealed (pre-drill state)"
    return 0
  fi
  fail "P3: rolled-back seal will not unseal — MANUAL INTERVENTION on $S_HOST (runbook: restore-drill.md, 'P3 fails and the rollback also failed')"
  return 1
}

step "P3: unseal with the ORIGINAL shares ($SEAL_SHARES_DIR)"
ORIG_UNSEALED=0
for share in "$SEAL_SHARES_DIR"/share-*.key; do
  [ -f "$share" ] || continue
  [ "$ORIG_UNSEALED" -ge 3 ] && break
  key=$(head -n1 "$share" | tr -d '[:space:]')
  run_on "$S_HOST" "docker exec $S_CONT bao operator unseal $key >/dev/null 2>&1" && ORIG_UNSEALED=$((ORIG_UNSEALED+1))
  st=$(run_on "$S_HOST" "docker exec $S_CONT bao status -format=json 2>/dev/null" 2>/dev/null | grep -oE '"sealed":\s*(true|false)' | head -1)
  [ "$st" = '"sealed": false' ] && break
done
st=$(run_on "$S_HOST" "docker exec $S_CONT bao status -format=json 2>/dev/null" 2>/dev/null | grep -oE '"sealed":\s*(true|false)' | head -1)
if [ "$st" != '"sealed": false' ]; then
  fail "P3: original shares did not unseal the restored seal (tried $ORIG_UNSEALED)"
  seal_rollback
else
  step "P3: original shares unsealed the restored seal ($ORIG_UNSEALED accepted)"

  step "P3: verify transit key round-trip (with the ORIGINAL seal root token)"
  B64=$(printf 'restore-drill-ok' | base64)
  ENC=$(sexec "$S_CONT" "write -field=ciphertext transit/encrypt/autounseal plaintext=$B64" 2>/dev/null | tail -1)
  DEC=$(sexec "$S_CONT" "write -field=plaintext transit/decrypt/autounseal ciphertext=$ENC" 2>/dev/null | tail -1)
  if [ "$DEC" = "$B64" ]; then
    step "P3: PASS — transit/autounseal encrypt+decrypt round-trips; auto-unseal for the cluster is intact"
    run_on "$S_HOST" "rm -rf $PRE_DRILL"
    step "P3: pre-drill data dir removed (restored seal verified as the current one)"
  else
    fail "P3: transit key round-trip failed (enc='${ENC:-<none>}', dec='${DEC:-<none>}')"
    seal_rollback
  fi
fi

# ===================================================================
REPORT="$REPORTS/openbao-restore-drill-$RESULT-$STAMP.txt"
{
  echo "OpenBao restore drill — $RESULT — $STAMP"
  echo "leader: $LEADER | node rebuild target: $T_NODE | seal: $S_NODE"
  echo "healthy nodes at preflight: $healthy/${#C_NODES[@]}"
  echo
  cat "$STEPS"
  echo
  echo "Result: $RESULT"
} > "$REPORT"
log "report: $REPORT"
[ "$RESULT" = "PASS" ] || log "NOTE: FAIL reported — see playbooks/restore-drill.md § on failure"
exit $( [ "$RESULT" = "PASS" ] && echo 0 || echo 1 )
