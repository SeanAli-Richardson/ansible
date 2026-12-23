#!/usr/bin/env bash
# openbao-unseal.sh — unseal an OpenBao container (Shamir) without letting
# the shares touch your shell history or the process table.
#
# Primary use: the seal node after a reboot (3 of 5 Shamir shares).
# Also works for a cluster node after the seal is lost, using that node's
# 3 of 5 RECOVERY shares from cluster-init.json.
#
# Usage (on the host running the container):
#   sudo bash openbao-unseal.sh                  # container openbao-seal, 3 shares
#   sudo bash openbao-unseal.sh openbao 3        # container openbao (cluster node), 3 shares
#
# Design (why a script instead of typing 'bao operator unseal <share>'):
#   * shares are typed at a hidden prompt (read -s) — never in argv, never
#     in bash history, never pasted into a screen/terminal that logs input
#   * each share is fed to 'bao operator unseal' through a pseudo-terminal
#     (util-linux 'script' wrapping 'docker exec -it'): the CLI's hidden
#     prompt reads the share off the pty, so it does not appear in `ps`
#   * if 'script' is unavailable, falls back to the positional-argument
#     form — the share is then briefly visible in `ps` on the host
#   * after every share the unseal progress is verified from 'bao status'
#     (OpenBao pretty-prints JSON, so all greps are whitespace-tolerant)
#
# Exit codes: 0 = unsealed, 1 = still sealed / aborted, 2 = environment error.

set -u

CONTAINER="${1:-${BAO_UNSEAL_CONTAINER:-openbao-seal}}"
THRESHOLD="${2:-3}"

command -v docker >/dev/null 2>&1 || {
  echo "ERROR: docker not found — run this on the host running the container." >&2
  exit 2
}

echo "Waiting for OpenBao in container '$CONTAINER' ..."
# NOTE: 'bao status' exit code reflects seal state (0 unsealed / 2 sealed /
# 1 error), so probe by OUTPUT, not exit code.
api_up=0
for _ in $(seq 1 30); do
  if docker exec "$CONTAINER" bao status -format=json 2>/dev/null | grep -q '"initialized"'; then
    api_up=1
    break
  fi
  sleep 2
done
[ "$api_up" -eq 1 ] || {
  echo "ERROR: cannot reach OpenBao in container '$CONTAINER' — is it running?" >&2
  exit 2
}

is_unsealed() {
  docker exec "$CONTAINER" bao status -format=json 2>/dev/null \
    | grep -Eq '"sealed"[[:space:]]*:[[:space:]]*false'
}
progress() {
  docker exec "$CONTAINER" bao status 2>/dev/null \
    | grep -E '^Unseal Progress' | awk '{print $3}'
}

if is_unsealed; then
  echo "OK: container '$CONTAINER' is already unsealed — nothing to do."
  exit 0
fi

echo "Container '$CONTAINER' is SEALED (unseal progress: $(progress))."
echo "You will be asked to type $THRESHOLD shares — any $THRESHOLD of the set."
echo "The shares are the base64 strings from seal-init.json (seal) or"
echo "cluster-init.json (recovery shares for a cluster node)."

HAVE_SCRIPT=0
command -v script >/dev/null 2>&1 && HAVE_SCRIPT=1

apply_share() {
  # $1 = share (from a shell variable; kept out of argv by the pty form)
  if [ "$HAVE_SCRIPT" -eq 1 ]; then
    printf '%s\n' "$1" | script -qc "docker exec -it $CONTAINER bao operator unseal" /dev/null \
      >/dev/null 2>&1
  else
    echo "WARN: util-linux 'script' not available — using the positional form;" \
      "the share is briefly visible in 'ps' on this host while it applies." >&2
    docker exec "$CONTAINER" bao operator unseal "$1" >/dev/null 2>&1
  fi
}

for i in $(seq 1 "$THRESHOLD"); do
  while :; do
    read -r -s -p "Unseal share $i/$THRESHOLD (hidden): " share
    echo
    if [ -z "$share" ]; then
      echo "Empty input — try again (or Ctrl-C to abort)."
      continue
    fi
    before="$(progress)"
    apply_share "$share"
    unset share
    sleep 1
    if is_unsealed; then
      echo "UNSEALED after share $i/$THRESHOLD. Container '$CONTAINER' is back."
      exit 0
    fi
    after="$(progress)"
    if [ -n "$after" ] && [ "$after" != "$before" ]; then
      echo "Share accepted — unseal progress now $after."
      break
    fi
    echo "Share NOT accepted (progress still '$after'). Check the share and try again."
  done
done

echo "FAIL: still sealed after $THRESHOLD shares. Verify the shares against" >&2
echo "      seal-init.json / cluster-init.json and re-run." >&2
exit 1
