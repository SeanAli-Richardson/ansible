# OpenBao Backup & Restore

## What is backed up

| Artifact | Command | Contents | Taken from | Cadence |
|---|---|---|---|---|
| Cluster snapshot | `bao operator raft snapshot save` | the **entire 5-node cluster**: every secret, policy, token, mount, transit key state | the **active leader** only | daily |
| Seal snapshot | same command, on the seal | the **entire seal node** (single-node raft ⇒ snapshot = full state, incl. the `transit/autounseal` key) | the seal node | daily |
| Shamir shares (seal, 3 of 5) | human custody | the only thing that can unseal the seal — i.e. the root of trust | Bitwarden (never on a server) | n/a |
| Cluster recovery keys (3 of 5) | human custody | re-encryption of the cluster root key if the seal key is ever lost | Bitwarden (never on a server) | n/a |

**The snapshot files are already encrypted** — with each cluster's barrier
key, which is itself protected by the unseal material. A stolen snapshot
without the shares / transit key is unreadable. The threat model to respect
is the *pairing*: snapshot + unseal material on the same machine = total
loss. Therefore:

- Snapshots live on the backup server (off all 5 VMs, off the seal host).
- Seal Shamir shares live in Bitwarden, never on any server.
- The backup server is **not** a node, not the seal host, and not a place
  where `secrets/seal.env` or `seal-init.json` files exist (`seal-init.json`
  holds the seal root token and the Shamir shares — it is the root of trust
  on the seal host).
- Optional: GPG-encrypt the files at rest anyway (`BAO_GPG_RECIPIENT`).

## RPO / RTO targets

- **Cluster:** RPO = 24 h (daily snapshot); RTO = ~5–15 min (one node:
  remove-peer + wipe + restart, automated; whole cluster: snapshot restore
  onto a fresh 5-node build — see `playbooks/failure-drills.md` F8).
- **Seal:** RPO = 24 h; RTO = ~5 min (restore drill-tested, Phase 3 of
  `openbao-restore-test.sh`).

## Layout on the backup server

```
/mnt/backups/openbao/                 (BAO_TARGET — keep off all OpenBao hosts)
├── cluster/openbao-cluster-<ts>.bao   daily, kept 35 days
├── seal/openbao-seal-<ts>.bao         daily, kept 30 days
├── manifests/openbao-manifest-<ts>.txt  sha256 per file, per run
└── drill/reports/openbao-restore-drill-<PASS|FAIL>-<ts>.txt
```

## Running it

**Daily cron on the bastion** (02:30, off-peak):

```cron
30 2 * * * BAO_TARGET=/mnt/backups/openbao /opt/openbao-ha/backups/scripts/openbao-backup.sh >> /var/log/openbao-backup.log 2>&1
```

The script finds the leader at runtime (no hardcoded leader), snapshots from
it, ships both snapshots to `$BAO_TARGET`, writes the sha256 manifest, and
prunes by retention. Token handling: the **cluster** root token is staged by
the operator on the runner at `$BAO_CLUSTER_TOKEN_FILE` (default
`/opt/openbao-ha/cluster-token`; 0600; from Bitwarden before the run, deleted
after). Do not confuse it with the nodes' `secrets/seal.env`, which holds the
*transit-seal scoped* token, not the cluster root. The **seal** root token is
read from `seal-init.json` on the seal host at run time (Ansible init:
`/opt/openbao-ha/bao-seal/seal-init.json`; manual runbook: `/root/seal-init.json`;
override with `BAO_SEAL_INIT_JSON`). Both tokens appear transiently in the
process list on the host where the `docker exec` runs, so run from an
internal bastion.

**Monthly restore drill** (maintenance window, ~15–20 min):

```bash
export BAO_MW=1 BAO_TARGET=/mnt/backups/openbao
/opt/openbao-ha/backups/scripts/openbao-restore-test.sh
```

See `playbooks/restore-drill.md` for the full procedure, abort paths, and
what a FAIL means.

## Why this design (short version)

- **Snapshot, not data-dir tar, for the cluster** — multi-node raft state is
  only consistent as the cluster's own snapshot; a tar of one node's data
  dir is a partial, unsafe artifact.
- **Seal = snapshot too** — a single-node raft cluster's snapshot *is* its
  complete data dir; no second mechanism needed.
- **The drill is the verification.** A backup you have not restored is a
  hope. Phase 1 restores the cluster snapshot and proves the secret is back
  on every node; Phase 2 rebuilds a node from cluster membership; Phase 3
  rebuilds the seal from its snapshot and proves the transit key still
  round-trips. CheckMK pings you if a drill report is >35 days old
  (`monitoring/checkmk/check_openbao_backups.sh`).
