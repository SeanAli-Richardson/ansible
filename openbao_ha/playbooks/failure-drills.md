# Playbook — Failure drill suite (quarterly)

The monthly restore drill (`restore-drill.md`) covers *backup* recovery.
This suite covers *operational* failure modes — the ones that would stop
secrets flowing even with perfect backups. Run quarterly, one drill per
session (~30 min each), logged in the same `drill/reports/` directory.

Drills F1–F5 are the fast ones; F6–F8 are the heavy ones (schedule a
proper window). Every drill ends with a line in
`drill/reports/failure-drill-<id>-<date>.txt`: outcome, duration, surprise.

Common setup: bastion + `bao` CLI with the cluster CA + a root token.
"Leader" = the node `bao operator raft list-peers` marks `leader`.

---

## F1 — Leader kill *(~5 min, no window needed)*

**Purpose:** prove failover is automatic and the VIP keeps serving.

1. Watch the e2e probe / ADC pool state on CheckMK.
2. `docker stop openbao` on the **leader** host.
3. Measure: time to a new leader (`list-peers`), time until the probe is
   green again (ADC health interval + pool re-election).
4. `docker start openbao` — the old leader comes back as a follower,
   auto-unsealed, resynced.

**Pass:** new leader elected <30 s; no secrets lost; app-visible blip ≈ one
health-check interval. *(Commissioning already demonstrated: ~15 s.)*

## F2 — Seal stop + manual unseal *(~10 min, short window)*

**Purpose:** prove the one manual step is actually executable under time
pressure, with shares retrieved from Bitwarden (not from muscle memory).

1. `docker stop openbao-seal` on the seal host.
2. Note: the cluster **stays up** (nodes only need the seal at restart).
3. Now `docker restart openbao` on any cluster node — it comes up
   **sealed** and stays that way until the seal is back.
4. Restore: `docker start openbao-seal`, unseal with 3 shares from
   Bitwarden, `bao read transit/keys/autounseal` on the seal, then
   unseal the waiting cluster node (a node retries transit unseal on
   restart; `docker restart` it again, or just confirm
   `bao status` on it).
5. Confirm the probe is green and the node is a voter.

**Pass:** total seal-down time measured and logged; the ceremony is
executed from the written runbook, not memory. This is the highest-value
cheap drill — the seal ceremony is the only truly manual step in the
system.

## F3 — ADC member down *(~5 min)*

**Purpose:** prove the front door sheds a node correctly.

1. In FortiADC, mark one pool member **down** (or stop that node).
2. Confirm: pool degrades to 4, probe stays green, no client errors.
3. Restore the member; confirm it returns to the pool.

**Pass:** zero client-visible impact; pool state transitions visible in
`check_fortiadc_pool` history.

## F4 — VIP name resolution *(~5 min, pick one layer)*

**Purpose:** confirm which layer actually serves `openbao.richardson.ca`
and that it fails the way the docs say.

Pick *one*: (a) temporarily point the VIP A record at a dead IP for 2
minutes on a test name — do **not** touch the live VIP; (b) better: verify
from an app-VLAN client that both `openbao.richardson.ca` and the direct
node FQDNs work, and record the TTL. The real lesson: **clients cache
DNS** — a broken VIP record is out for everyone for as long as their
cache lives. Mitigation already in place: short TTL on the VIP record
(verify it's actually ≤300 s; this is a config check, not a drill).

## F5 — Token revocation as emergency stop *(~5 min)*

**Purpose:** prove the kill-switch.

1. On the seal: `bao token revoke <seal-token>` — the 720 h
   encrypt/decrypt token the cluster uses for auto-unseal.
2. `docker restart` a cluster node: it now comes up **sealed and cannot
   self-unseal**.
3. Restore: create a fresh token with the `autounseal` policy (or the seal
   is a single-node cluster — `bao token create -policy=root`… no: make a
   new 720 h periodic token under the `autounseal` policy), drop it into
   the node's `secrets/seal.env`, restart.
4. Document the exact commands. This is also your "seal token rotation"
   drill.

**Pass:** you have a written, tested emergency-stop + recovery.
*(Note: revoking the seal token takes the whole cluster down on next
restart — that's the point; it is your R8 mitigation.)*

## F6 — Three-node loss + recovery *(~30 min, real window)*

**Purpose:** prove the quorum boundary and the rejoin path at the worst
normal failure.

1. Stop the leader + two followers (3 down, 2 up = no quorum).
2. Confirm: cluster refuses writes; probe CRITs; **no split brain** (two
   up can't elect — this is the math, verify it holds).
3. Restart the three nodes; watch them rejoin, resync, elect.
4. Confirm 5 voters, probe green.

**Pass:** the system does exactly what the topology says it will.

## F7 — Disk full on one node *(~10 min)*

**Purpose:** prove the data-disk check (in `check_openbao_node.sh`) and
the recovery path.

1. `docker exec openbao sh -c 'dd if=/dev/zero of=/openbao/file/fill bs=1M count=<to ~85%>'`
   on a follower (NOT the leader first — leader's disk full is the harder
   case; start with a follower).
2. Watch the CheckMK disk WARN→CRIT transition.
3. Delete the fill file; confirm raft log space recovers and the node is
   healthy.

## F8 — Full cluster rebuild from snapshot *(~1–2 h, real window)*

**Purpose:** the worst case: all five hosts gone (data-center fire,
ESXi cluster loss). Rebuild the cluster from the last snapshot on **new
hosts** and prove the secret is back.

This is the one drill that genuinely destroys state — do it on a staging
ESXi cluster or 5 spare VMs, never in production.

1. Provision 5 fresh VMs with the repo's compose files (certs: new certs
   from the **same CA** — the CA key outlives the cluster; SANs identical).
2. **Restore on ONE node first** — this matters: a cross-cluster
   `snapshot restore` (different cluster_id) into an already-formed 5-node
   cluster can break the cluster mid-restore (upstream issue
   openbao/openbao#2455). The safe sequence is single-node-first:
   - bring up node 1, init it with throwaway recovery keys, unseal,
   - `bao operator raft snapshot restore -force <last-cluster-snapshot>`
     (directly on node 1, `-force` because the cluster_id differs),
   - **then** unseal with… the snapshot's barrier key material: for
     transit auto-unseal, node 1's config still points at the seal — so
     unsealing the restored node 1 works the *normal* way (the seal is
     unchanged and still alive — it was never part of this disaster).
3. Only now join nodes 2–5 (their `retry_join` blocks do it automatically
   on startup).
4. Verify: 5 voters, leader up, `bao kv get` returns pre-disaster data on
   every node, probe green against the new pool.
5. Decommission the staging VMs, keep the report.

**Pass:** RTO measured end-to-end. This number goes in the risk
assessment's 6-month review (R8/R10 evidence).

---

## Cadence & scoring

- F1–F5: quarterly, any month. F6–F8: semi-annually (F8 at least annually
  in staging).
- A drill's *surprise* is worth more than its pass: log every
  unexpected behavior — that's the risk register's input for the next
  quarterly review (RISK_ASSESSMENT §7: re-score with the drill log
  attached).
- If a drill can't be run at all (no staging hosts, no window), that's a
  **finding** — untested recovery path, say so in the log, don't mark it
  N/A.
