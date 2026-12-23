#!/usr/bin/env bash
# check_openbao_backups.sh — backup freshness + restore-drill currency.
# Run on the host that can read the backup target (mount it, or run on the
# backup server). Thresholds match backups/README.md.
set -u

BACKUP_ROOT="${BAO_BACKUP_ROOT:-/mnt/backups/openbao}"
SEAL_WARN_H="${BAO_SEAL_WARN_H:-48}"      # newest seal snapshot older than this → WARN
SEAL_CRIT_H="${BAO_SEAL_CRIT_H:-96}"
CLUSTER_WARN_D="${BAO_CLUSTER_WARN_D:-8}"
CLUSTER_CRIT_D="${BAO_CLUSTER_CRIT_D:-16}"
DRILL_CRIT_D="${BAO_DRILL_CRIT_D:-35}"    # last successful restore drill report

[ -d "$BACKUP_ROOT" ] || { echo "UNKNOWN - backup root $BACKUP_ROOT not readable here"; exit 3; }

now=$(date +%s)
newest() { # $1=dir $2=file glob → age in seconds of newest match (or fails if none)
  local f
  f=$(find "$1" -maxdepth 1 -type f -name "$2" -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)
  [ -n "$f" ] || return 1
  local m; m=$(stat -c %Y "$f" 2>/dev/null) || return 1
  echo $(( now - m ))
}

crit=""; warn=""; ok=""

age_s=$(newest "$BACKUP_ROOT/seal" "*.bao") || age_s=""
if [ -z "$age_s" ]; then
  crit="$crit seal(no seal snapshot found under $BACKUP_ROOT/seal — first backup never ran?)"
else
  age_h=$(( age_s / 3600 ))
  [ "$age_h" -ge "$SEAL_CRIT_H" ] && crit="$crit seal(newest seal snapshot is ${age_h}h old, limit ${SEAL_CRIT_H}h)"
  [ "$age_h" -ge "$SEAL_WARN_H" ] && [ "$age_h" -lt "$SEAL_CRIT_H" ] && warn="$warn seal(newest seal snapshot ${age_h}h old)"
  ok="$ok seal(${age_h}h old)"
fi

age_s=$(newest "$BACKUP_ROOT/cluster" "*.bao") || age_s=""
if [ -z "$age_s" ]; then
  crit="$crit cluster(no cluster snapshot under $BACKUP_ROOT/cluster)"
else
  age_d=$(( age_s / 86400 ))
  [ "$age_d" -ge "$CLUSTER_CRIT_D" ] && crit="$crit cluster(newest cluster snapshot ${age_d}d old, limit ${CLUSTER_CRIT_D}d)"
  [ "$age_d" -ge "$CLUSTER_WARN_D" ] && [ "$age_d" -lt "$CLUSTER_CRIT_D" ] && warn="$warn cluster(newest snapshot ${age_d}d old)"
  ok="$ok cluster(${age_d}d old)"
fi

age_s=$(newest "$BACKUP_ROOT/drill/reports" "*PASS*.txt") || age_s=""
if [ -z "$age_s" ]; then
  crit="$crit drill(no successful restore-drill report under $BACKUP_ROOT/drill/reports — run backups/scripts/openbao-restore-test.sh)"
else
  age_d=$(( age_s / 86400 ))
  [ "$age_d" -ge "$DRILL_CRIT_D" ] && crit="$crit drill(last successful restore drill ${age_d}d ago, limit ${DRILL_CRIT_D}d)"
  ok="$ok drill(${age_d}d old)"
fi

if [ -n "$crit" ]; then echo "CRIT - openbao backups:$crit$ok"; exit 2; fi
if [ -n "$warn" ]; then echo "WARN - openbao backups:$warn$ok"; exit 1; fi
echo "OK - openbao backups:$ok"
exit 0
