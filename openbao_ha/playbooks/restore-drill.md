# Playbook — Monthly restore drill (automated, one command)

**What it does:** `backups/scripts/openbao-restore-test.sh` runs three
phases against the *live* cluster and proves the backup artifacts restore:

| Phase | Proves | Worst-case impact if it stops halfway |
|---|---|---|
| 1. Cluster snapshot round-trip | today's snapshot restores; secret gone → restored on all 5 nodes | writes lost between snapshot and restore (maintenance window ⇒ none expected) |
| 2. Node rebuild | a dead node's data dir can be wiped; node auto-unseals + resyncs as a voter | that node is down (4/5 still serving) |
| 3. Seal restore | the seal can be rebuilt from its snapshot + original shares; transit key round-trips | seal down for the duration (cluster keeps running — nodes only need the seal on *their own* restart) |

Total time ~15–20 min. It degrades the cluster, hence the gate.

## Before you start (10 min)

1. **Maintenance window** acknowledged in the change calendar; app teams
   told no writes to OpenBao are *guaranteed* for the next ~30 min
   (phase 1's delete-then-restore window is seconds; phases 2–3 are
   additive but the window keeps the story simple).
2. **Fresh backup first** — run `openbao-backup.sh` today. Phase 1 and 3
   restore *the newest artifact*, so the drill must not run on a stale
   snapshot.
3. **Seal shares staged** on the machine where you run the drill:
   ```bash
   mkdir -m 700 /tmp/openbao-shares
   # paste the 3 seal Shamir shares (from Bitwarden) into share-1.key … share-3.key
   export BAO_SEAL_SHARES_DIR=/tmp/openbao-shares
   ```
   Shares come from Bitwarden and are **deleted after the drill**.
4. **Prereqs on the runner:** `python3`, `docker` (local mode) or SSH to
   all 5 hosts + seal host (production mode, key auth, `BatchMode`).
5. **CheckMK is watching** — expect WARN/CRIT flaps on
   `check_openbao_cluster` (node down during phase 2) and the e2e probe
   (pool member down). This is the drill; note the window so the on-call
   can close the ticket as drill.

## Run

```bash
export BAO_MW=1            # maintenance-window acknowledgement (required)
export BAO_TARGET=/mnt/backups/openbao
# production mode (bastion): BAO_HOSTS_FILE defaults to ../hosts, hosts are FQDNs
# local test mode (single machine): export BAO_LOCAL_MODE=1
bash /opt/openbao-ha/backups/scripts/openbao-restore-test.sh
```

Watch the log; each phase prints `P1:`/`P2:`/`P3:` steps. Exit 0 = PASS,
exit 1 = FAIL (a report is written either way to
`$BAO_TARGET/drill/reports/openbao-restore-drill-<RESULT>-<ts>.txt`).

## Expected healthy signs (what PASS means)

- P1: probe secret deleted, snapshot restored on the leader, **same marker
  value read back on all 5 nodes** (replication caught up).
- P2: target node unsealed by itself (transit auto-unseal worked with a
  wiped data dir — the transit key survived the node's death), listed as a
  **voter** in `list-peers`, reading cluster data.
- P3: seal booted fresh, original shares unsealed it, and
  `transit/encrypt|decrypt autounseal` round-trips — i.e. the cluster's
  auto-unseal chain is intact after the seal was *replaced by its backup*.

## If a phase fails

**Don't panic-dump the cluster.** Each phase is designed to leave the
system in a known state:

- **P1 fails mid-restore** (e.g. restore rejected): the cluster is at the
  pre-drill state; the probe secret may be deleted. Recreate it
  (`bao kv put probe/drill marker=...`) and re-run the backup + drill in a
  later window. If the *snapshot file* is the problem, the backup cron is
  sick — fix it, re-snapshot, re-drill.
- **P2 leaves the node down**: the cluster is 4/5 and fully operational
  (quorum 3). Diagnose on the node host: `docker logs $T_CONT`, `journalctl
  -u docker`, then `docker start $T_CONT`. If it won't rejoin, follow
  `README.md` → *Node that won't rejoin*: wipe + restart is the recovery;
  the node is a voter again once it joins. Log it; it's now a **finding**.
- **P3 auto-rolled the seal back** (you'll see "ABORT PATH" in the log):
  the seal is back to pre-drill state and unsealed — cluster fine. The
  *snapshot* of the seal or the *shares* are the suspect. Verify the share
  files against Bitwarden (they're 32-byte base64, no trailing junk),
  re-run `openbao-backup.sh` for a fresh seal snapshot, re-drill. If the
  seal snapshot itself won't restore, escalate: this is the one backup
  whose failure has no automatic fallback — the pre-drill data dir may
  still exist at `/opt/openbao-ha/bao-seal/data.pre-drill-*` until the
  next successful drill.
- **P3 fails and the rollback also failed** (the log says MANUAL
  INTERVENTION): the seal host is the priority. If the pre-drill dir
  exists: stop the container, `rm -rf data && mv data.pre-drill-* data`,
  start, unseal with 3 shares, verify `transit/keys/autounseal`. If no
  pre-drill dir: the seal is unrecoverable from local state — stop every
  cluster node (so no node can unseal against a half-state), restore the
  seal from the newest seal snapshot into a fresh data dir, unseal with
  the original shares, verify, then restart the cluster nodes one by one.
  This is the rarest branch; if you're in it, call the person who holds
  the shares before you type.

## After the drill (5 min)

1. `rm -rf /tmp/openbao-shares` (the staged shares).
2. Confirm CheckMK is back to OK on: cluster check, e2e probe, ADC pool,
   seal-node check.
3. Confirm `check_openbao_backups` sees a fresh PASS report (<24 h old).
4. Close the maintenance-window note; file any findings as tickets.
5. **The report file *is* the audit trail.** It's what the risk
   assessment's 6-month review is scored against ("demonstrably true, not
   aspirational" — RISK_ASSESSMENT §7).

## Cadence

- **Monthly** during the first 6 months (builds the habit, catches
  config drift while it's cheap).
- **Quarterly** once 6 consecutive PASS reports are in the log.
- **Always** after: an OpenBao version upgrade, a PKI rotation, a FortiADC
  change, a VM migration, or any host that touched the seal node.
