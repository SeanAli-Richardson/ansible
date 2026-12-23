# Risk Assessment — OpenBao HA Cluster (openbao.richardson.ca)

**Scope:** the self-hosted 5-node OpenBao 2.7.3 cluster described in `README.md`
(integrated Raft storage, transit auto-unseal via a local seal node, FortiADC HA
pair front door, ESXi host layer with DRS/vSphere HA), and the application
integration pattern (fetch-at-start → environment variable / cached file).

**Rating scale:** Likelihood and Impact rated 1–5. Exposure = L × I.
- **1–4 low · 5–9 medium · 10–14 high · 15–25 critical**
- Availability risks are rated for *critical application* impact (secret fetch
  failure on a system that cannot start without it), because that is the stated
  mission.

**Review date / owner:** initial assessment, 2026-12; review quarterly and after
any topology or drill-program change.

---

## 1. System summary

- **Cluster:** 5 OpenBao nodes, integrated storage (Raft), quorum 3/5 → tolerates
  any 2 node failures. Split-brain is structurally impossible (two groups can't
  both hold 3-of-5).
- **Auto-unseal:** transit key held by a dedicated single-node "seal node"
  (Shamir-sealed, 5 shares / threshold 3), co-located on node 1's host at
  ports 8210/8211. Cluster nodes auto-unseal on every restart; the seal node is
  the one manually-unsealed component.
- **Front door:** FortiADC HA pair, VIP `openbao.richardson.ca` (IP assigned on the
  FortiADC; node subnet `172.16.20.0/24`),
  L4 pass-through, health-checked pool of the 5 nodes.
- **Host layer:** VMs on an ESXi cluster (guest OS SLES 15 SP7, fleet-managed
  via SUSE Manager, fully patched at deploy prep), DRS anti-affinity (separate
  physical hosts where possible), vSphere HA restarts.
- **Backups:** seal-node snapshot daily + cluster snapshot weekly, off-box;
  monthly restore drill (see `backups/`).
- **Monitoring:** CheckMK — central cluster check, per-node checks, end-to-end
  app-VLAN probe, FortiADC pool check, backup freshness (see `monitoring/`).
- **App integration:** fetch at start into env var / local cached file, with
  retry + last-known-good fallback (see §3, R7).

## 2. Risk register

| ID | Risk | L | I | Exposure | Status |
|----|------|---|---|----------|--------|
| R1 | Quorum loss (≤2 of 5 nodes available) | 2 | 5 | 10 | Mitigated, residual medium |
| R2 | Front-door failure (FortiADC pair, DNS, VIP) | 2 | 5 | 10 | Mitigated, residual medium |
| R3 | Seal node down / unsealable | 2 | 4 | 8 | Mitigated, residual medium |
| R4 | Seal data (transit key) lost | 1 | 5 | 5 | Mitigated, residual low |
| R5 | Key material lost (Shamir shares, recovery keys, root token) | 1 | 5 | 5 | Mitigated, residual low |
| R6 | Certificate expiry (825d certs / 10y CA) | 2 | 4 | 8 | Mitigated, residual low |
| R7 | App cold start during OpenBao outage (env-var pattern) | 3 | 4 | 12 | Mitigated, residual medium |
| R8 | Correlated failure: host/ESXi event hits apps and OpenBao simultaneously | 2 | 5 | 10 | Mitigated, residual medium |
| R9 | Operator error (firewall, HCL, ADC config push) | 3 | 4 | 12 | Mitigated, residual medium |
| R10 | Secret rotation staleness in env-var pattern (security, not availability) | 3 | 3 | 9 | Accepted, documented |
| R11 | Single-node data corruption | 2 | 2 | 4 | Mitigated, residual low |
| R12 | Split-brain | — | — | 0 | **Eliminated by design** |
| R13 | Software defect / upstream behavior change | 2 | 4 | 8 | Mitigated, residual low |
| R14 | Key-person dependency (no vendor support contract) | 3 | 3 | 9 | Mitigated, residual medium |
| R15 | Backups silently fail / restore fails when needed | 2 | 5 | 10 | Mitigated, residual medium |

### R1 — Quorum loss (cluster below 2-of-5 down)
- **Causes:** two simultaneous host failures (needs DRS to have co-scheduled 3+
  VMs on 2 hosts), bad firewall/vSwitch change, network partition of 3+ nodes.
- **Mitigations in place:** DRS anti-affinity; **verify the ESXi cluster has ≥5
  hosts** (5 VMs + seal VM need 6 slots — the seal shares node1's host, so 5
  hosts suffice, but confirm it); quorum alarm at 2-of-5 down (CheckMK, `RISK`
  threshold); partition drill (playbooks/failure-drills.md D7).
- **Residual:** a *correlated* ESXi event (firmware bug, storage array) could
  take 3 VMs at once. That is the R8 territory. Acceptable at this scale.

### R2 — Front-door failure
- **Causes:** both FortiADC appliances (hardware or a bad HA-synced config
  push), DNS outage for the VIP FQDN, VIP misconfiguration.
- **Mitigations:** HA pair (existing, maintained platform); pool-member and
  pair-level monitoring; end-to-end probe from app VLAN (catches every layer
  at once); annual maintenance-window drill (D9); short DNS TTLs.
- **Residual:** during a pair failure, a healthy cluster is unreachable through
  the standard door — operator fallback: point app clients at per-node FQDNs
  directly. App-VLAN → node 8200 is standing (per-node `api_addr` 307
  fallback), and the node certs carry both the node FQDN and the VIP SAN, so
  TLS still verifies end-to-end. This fallback path is **drilled, not assumed**
  (D9 / F4).

### R3 — Seal node down / unsealable
- **Impact nuance:** a running cluster is *unaffected* — auto-unseal matters
  only at node (re)start. Risk materializes when a cluster node must restart
  while the seal is down/sealed: that node sits sealed until a human unseals
  the seal node.
- **Mitigations:** alert on seal sealed-state (CheckMK, critical); seal host
  failure runbook step (after vHA recovery: unseal seal node first, then start
  node1); the cluster runs 4/5 meanwhile (quorum intact).
- **Residual:** human-in-the-loop recovery time for node1 after a seal-host
  failure. Bounded and documented. Consider moving the seal node to its own
  host/vSwitch if node1's host is the most failure-prone.

### R4 — Seal data (transit key) lost
- **Consequence:** cluster can no longer auto-unseal; recovery = recovery-key
  ceremony (3 of 5) + seal migration. Data is recoverable but it is a
  multi-hour, high-stress event.
- **Mitigations:** daily seal snapshot, off-box, 14-day retention; **monthly
  restore drill actually restores the seal and proves the wrapping key + token
  still work** (backups/scripts/openbao-restore-test.sh) — this is the single
  most valuable drill in the program.
- **Residual:** low, provided the drill cadence holds.

### R5 — Key material lost
Shamir shares (5×3-of-5 on the seal), cluster recovery keys (5×3-of-5), root
tokens, seal token, CA key.
- **Mitigations:** stored in the corporate password manager with
  distribution/escrow (recovery shares: split custody, not one vault entry);
  CA key offline; documented who holds what in `backups/README.md` §Custody.
- **Residual:** low. Escrow review annually.

### R6 — Certificate expiry
- **Mitigations:** CheckMK cert-expiry check (WARN 30d / CRIT 7d) on every
  node; rotation runbook in README (regen via `generate-certs.sh`, rolling
  restart, one node at a time).
- **Residual:** low.

### R7 — App cold start during OpenBao outage
The env-var pattern means *running* apps are safe (secret in memory), but every
**cold start** during an outage fails: container restarts, deployments,
scale-ups, crash recovery.
- **Mitigations (required standard for every integrating app):**
  1. **Last-known-good cache** — fetch script persists the secret to a local
     `0600` file, refreshed by timer; startup path is *live fetch → fall back to
     cached file → start anyway*. A cold start during an outage then succeeds
     with the previous value.
  2. **Retry with backoff + jitter**, bounded window (default 5 min) before
     hard failure.
  3. **Fail-fast decisions documented per app**: which systems may start with
     a cached secret, which must not (e.g., systems that would act on a
     >48h-stale credential — pair with a staleness check in the fetch script).
- **Residual:** medium. An outage longer than the cache's usefulness + a cold
  start + no cached secret = a failed start. This is the realistic worst case
  for a self-hosted secrets manager; the commercial alternative does not
  remove it, it only relocates the dependency (see §4).

### R8 — Correlated failure (ESXi)
The same event that darkens OpenBao VMs restarts app VMs that then fail
(R7). **This is the highest-leverage mitigation in the whole program.**
- **Mitigations:** OpenBao VMs on a **separate ESXi cluster or at minimum
  separate vDS switch/uplink fabric** from critical app workloads; DRS
  anti-affinity; vSphere HA restart priorities (OpenBao + seal: high).
- **Residual:** datacenter-level events (power, HVAC, core switch) hit
  everything regardless. That is beyond this system's scope and the business
  DR conversation.

### R9 — Operator error
Bad firewall rule, HCL typo pushed to 5 hosts, config push to the ADC pair.
- **Mitigations:** all config lives in this Git repo (versioned, reviewed,
  auditable); `docker compose config` + the e2e probe gate every change;
  changes applied one node at a time (rolling) so a bad HCL can't sink the
  cluster; FortiADC config in the config-management system; backups make any
  error recoverable.
- **Residual:** medium — error is always the most likely failure; the controls
  bound its blast radius, they don't prevent it.

### R10 — Rotation staleness (accepted)
Env-var pattern = no live rotation; a rotated credential stays in running apps
until restart. Accepted trade-off of the pattern; apps needing live rotation
get a native OpenBao integration (SDK / agent) instead of the script pattern.
Documented per-app in the integration register.

### R11 — Single-node data corruption
Raft replicas make single-node loss non-event; recovery runbook in
README (§Node loss / seed loss). **Residual: low.**

### R12 — Split-brain: eliminated
With 5 voters, no partition can produce two quorum groups. A minority partition
cannot commit; on reconnection it resyncs (drill D7 proves it). No residual
risk — this was a stated concern and it is structurally closed.

### R13 — Software defect / upstream change
- **Mitigations:** pinned image version (2.7.3, digest-pinned at deploy time);
  upgrade runbook (rolling, one node, verify rejoins); watch the OpenBao
  project (CNCF) release notes; PoC gate: no production cutover until the
  drill suite passes on the target version.
- **Residual:** low for a stable 2.x line; the upgrade procedure is the
  control.

### R14 — Key-person dependency (no vendor support)
This is the honest cost of self-hosting: no SLA-backed expert at 3 a.m.
- **Mitigations:** everything operational is documented *in this repo*
  (runbook, risk assessment, playbooks, monitoring); the drill schedule
  institutionalizes the knowledge (the team has already demonstrated
  failover, rejoin, and will demonstrate restore); OpenBao is a CNCF project
  with active community and is ≈1:1 operationally compatible with HashiCorp
  Vault, so external expertise (consultants, contractors, the future
  commercial-vendor scenario) transfers with minimal retraining.
- **Residual:** medium, trending down as drill history accumulates. Revisit at
  the 6-month review: if incident load or criticality grows, the commercial
  option re-enters the decision (see §4).

### R15 — Backups silently fail / restore fails when needed
- **Mitigations:** backup job monitored (CheckMK freshness check — CRIT when
  the newest seal backup > 48h or cluster snapshot > 8 days, and **CRIT when
  the last successful restore drill report is > 35 days old**); restore is
  automated and monthly, not a paper procedure; off-box target.
- **Residual:** medium until the first two consecutive green drills; then low.

## 3. The application-integration risk (the stated fear, in full)

> "Key applications need to pull secrets from OpenBao for critical systems to
> keep functioning — what if OpenBao is not accessible?"

Failure map for the fetch-at-start pattern:

| Failure point | What breaks | Window | Mitigation |
|---|---|---|---|
| Running apps | **Nothing** — secret is in memory | — | (pattern's strength) |
| Cold start during outage | process/container fails to start | until OpenBao returns OR cache exists | last-known-good file + retry/backoff (R7) |
| Correlated ESXi event | apps restart *and* OpenBao is down | event duration | separate cluster/fabric (R8) |
| VIP/DNS/ADC failure | all fetches fail, cluster healthy | until front door fixed | pair monitoring + probe + annual drill (R2) |
| Seal node down | new/starting nodes stay sealed; running cluster fine | until human unseals | alert + runbook step (R3) |
| Short-TTL credentials | running apps holding expiring tokens | TTL length | use static/long-lived creds for env-var apps; live-integration for the rest (R10) |
| Fetch-script fragility | no retry/timeout → crash loop | immediate | mandatory script standard (R7) |
| Total cluster loss (≤2/5 up) | everything above + operator rebuild | hours | quorum alarm, restore drill, DR playbook (R1/R15) |

**Bottom line:** the pattern already converts "OpenBao dark" from a *running
system* outage into a *new start* problem, and the cache + retry +
uncorrelated-placement program shrinks even that to an edge case. The residual
is honest: a long total outage + a cold start + a no-cache app = a failed
start. That residual exists with the commercial product too; see next section.

## 4. Commercial alternative, analyzed honestly

| Option | What you buy | What you still carry |
|---|---|---|
| **Vault SaaS / HCP** | vendor-operated, internet connectivity = the dependency | latency + WAN in the critical path; **total outage when internet or the vendor is down**; data leaves the building; per-key/node pricing; still *your* integration code, still *your* app cold-start risk |
| **HashiCorp Vault on-prem (self-managed, licensed)** | support contract, SLA, vendor accountability, (optionally) their managed services expertise | the exact same topology this repo describes — you still operate the 5 nodes, the seal equivalent, the LB, the backups. You are buying "someone to call", not reliability |
| **OpenBao self-hosted (this project)** | full control, zero license cost, CNCF community, skills that transfer 1:1 to Vault | the support gap (R14) — mitigated by docs + drills, not eliminated |

Two structural observations:

1. **SaaS moves the single point of failure onto the WAN.** For on-prem
   critical systems, "the internet is down" is a *more* likely outage cause
   than "our 5-node cluster lost quorum on a 6-host ESXi cluster with
   anti-affinity rules". The user's instinct here is correct: the SaaS option
   trades a managed service for a dependency the infrastructure team cannot
   control or drill.
2. **On-prem HashiCorp is this project plus a phone number.** Every
   operational risk in §2 (R1–R15 except the licensing ones) applies
   identically to licensed Vault on the same ESXi cluster, because the
   architecture — quorum, seal/KMS, front door, backups, cold-start
   integration — is the same architecture. The support contract does not
   reduce R1, R7, R8, or R15; it accelerates R13/R14 (exotic bugs, deep
   questions). So the purchase is justified *only* if the 6-month review
   shows self-hosted support demand exceeding in-house capacity.

## 5. Monitoring & drill program (the mitigation engine)

Monitoring (`monitoring/checkmk/`): central cluster check (quorum, leader,
seal state, cert expiry, VIP reachability), per-node agent checks, end-to-end
app-VLAN probe (DNS → VIP → pool → TLS → secret read, 1/min), FortiADC pool
check, backup-freshness + restore-drill-overshoot checks.

Drill schedule (playbooks in `playbooks/`):

| Cadence | Drill |
|---|---|
| Monthly | **Restore drill** (automated: seal + cluster snapshot restored to scratch containers, data verified) |
| Quarterly | Leader failover; 2-node failure; single-node partition/rejoin |
| Semi-annual | Seal-node-down + node restart; seal-host vHA recovery scenario |
| Annual | FortiADC pair maintenance window (VIP failover + bad-config recovery); DNS outage; full DR rebuild on scratch infra |

Each drill produces a signed-off record; two consecutive failed/missed drills
of the same type = project-level risk review (the risk register's "residual"
ratings assume the program actually runs).

## 6. Assumptions & dependencies

1. ESXi cluster ≥5 hosts (confirm; see R1) with DRS anti-affinity honored.
2. FortiADC pair is a maintained, monitored platform asset (it already is).
3. Corporate DNS is redundant and the VIP zone is managed with short TTLs.
4. OpenBao VMs get their own cluster/fabric separation (R8) — *to be
   implemented, flagged as a precondition for cutover*.
5. Bastion/ops VM with docker + SSH access to all 6 VMs for backup/restore
   automation; its disk holds nothing secret (backups go off-box).
6. Key custody: password manager + split-escrow per `backups/README.md`
   §Custody; at least 2 people hold quorum of every key set.
7. App teams adopt the fetch-script standard (cache + retry) before
   connecting critical systems.

## 7. Overall conclusion

**Verdict: proceed with self-hosted OpenBao, conditional on the program running.**

The architecture is sound and — unusually for a risk assessment — most of the
classic secrets-manager risks are *structurally* closed rather than managed:
split-brain is mathematically impossible at 5 voters; cold-start dependency is
bounded by the fetch pattern and shrinkable by the cache standard; failover
needs no external brain because Raft *is* the failover. The validated
deployment (this repo) has already demonstrated leader failover, 2-node
tolerance, auto-unseal on restart, and node rejoin.

What remains is operational, not architectural: the residual risk is dominated
by **people, processes, and the host platform** (R7, R8, R9, R14, R15), and
every one of those has a control that is *cheap and boring* — separate
fabric, versioned config, monitored backups, a monthly automated restore
drill, and a written runbook for the one manual step (seal unseal). Boring
controls are the kind that survive.

The commercial comparison is decisive in one direction and neutral in the
other: SaaS adds a WAN dependency the infrastructure team cannot drill, and
on-prem licensing buys a phone number without changing a single line of this
risk register. The honest price of self-hosting — support at 3 a.m. — is real
(R14) and is mitigated by documentation and drill habit, not by a contract.
**Recommendation:** proceed; re-score this register at the 6-month review with
the drill log attached, and keep the commercial option warm as the exit path
if (a) incident load exceeds in-house capacity, or (b) criticality grows
beyond what the team is prepared to own. With the drill program running
routinely, this infrastructure will be supported as competently as any
other platform in the environment — because, after six months of logged
drills, that is demonstrably true, not aspirational.

---
*Companion documents: `README.md` (deployment + operations), `fortiadc.md`
(front door), `monitoring/checkmk/` (CheckMK checks + implementation),
`backups/` (backup/restore automation + playbooks), `playbooks/` (drill
suite).*
