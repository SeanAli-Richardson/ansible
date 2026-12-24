# OpenBao HA — 5-Node Raft Cluster with Transit Auto-Unseal

Five OpenBao containers (one `docker-compose.yml` per host) form an integrated-storage
(Raft) cluster. A sixth container — the **seal node** — is a single-node OpenBao holding
a transit key that wraps the cluster's root key, so **every node unseals itself on
restart; no key ceremony anywhere in the day-to-day**.

No Postgres, no KMS cloud dependency, no external storage: the Raft log *is* the
storage, replicated across the five nodes.

## Topology

```
            office LAN (UI/API on :8200)
        ┌─────────┬─────────┬─────────┬─────────┬─────────┐
        │ bao-01  │ bao-02  │ bao-03  │ bao-04  │ bao-05  │   5 Raft voters
        │  .124   │  .125   │  .126   │  .127   │  .128   │   (172.16.20.x)
        │   :8200 │   :8200 │   :8200 │   :8200 │   :8200 │   API/UI (TLS)
        │   :8201 │   :8201 │   :8201 │   :8201 │   :8201 │   raft transport
        └────┬────┴────┬────┴────┬────┴────┬────┴────┬────┘
             └──────────┴─────────┴─────────┴─────────┘  (all-to-all 8200/8201)
             ▲                                        ▲
             │ FortiADC VIP pool, L4 pass-through     │
             │ openbao.richardson.ca → VIP IP TBD     │
             ▼                                        │
   ca-wpg-openbao-01.richardson.ca (bao-01) also runs  │
   the seal node on :8210 (API) / :8211 ──────────────┘
             ┌────────────────────────────────┐
             │ seal node (Shamir, 5 keys/3)   │  ← the ONE manual step:
             │ holds transit key "autounseal" │    unsealed by hand on boot
             └────────────────────────────────┘
```

The **front door** is a FortiADC VIP (`openbao.richardson.ca`; VIP IP TBD on the FortiADC HA pair, node subnet `172.16.20.0/24`)
load-balancing the five nodes' 8200 ports, L4 pass-through (TLS is
end-to-end; the ADC never touches key material or unseals anything). Full
spec, health-check semantics, and the per-node `api_addr` / 307-fallback
rationale: **`fortiadc.md`**. The VIP is the primary door for applications and
the UI. Because each node's `api_addr` is its own FQDN (not the VIP), the 307
redirect fallback during leader elections routes to node FQDNs directly, so
app VLANs keep 8200 open to the nodes (see `fortiadc.md` § firewall).

Failure tolerance (quorum = 3 of 5):

| Nodes up | Cluster |
|---|---|
| 5 | normal |
| 4 | normal |
| 3 | **still fully operational (quorum)** |
| 2 | unavailable — no quorum |

## Deployment (Ansible, recommended)

The repeatable path is the standalone Ansible project in [`ansible/`](ansible/README.md). It renders the per-node config from templates, provisions the five hosts, runs the one-time init ceremonies, and verifies — and it is built to be exported from Gitea and run on the work system with only Ansible installed (no home-lab dependencies; nothing calls back to this repo).

```bash
cd ansible
ansible-playbook -i inventory/inventory.yaml plays/deploy.yaml
```

See `ansible/README.md` for the VIP-IP-TBD handling, the Docker prereq, and day-2 notes. The manual step-by-step below (Steps 0–5) documents exactly what those plays do, and remains the manual fallback / reference. The `bao-0X/` files in this repo are the manual/reference copies; the Ansible templates (`ansible/roles/*/templates/`) are the source of truth.

## Prerequisites

- 5 hosts: `ca-wpg-openbao-01.richardson.ca` (172.16.20.124) … `ca-wpg-openbao-05.richardson.ca` (.128). The seal node co-lives on node 1's host; it can move to a 6th host — see note in its compose file.
- Host OS: **SLES 15 SP7** on all five nodes, fleet-managed via SUSE Manager and fully patched (all outstanding updates applied) ahead of this deployment.
- Docker Engine + Compose v2 on each host.
- DNS: the 5 node FQDNs + the VIP name `openbao.richardson.ca` (→ VIP IP TBD on the FortiADC, A record, TTL ≤ 300 s) resolvable on **all** hosts and in the app VLANs.
- Firewall: TCP 8200/8201 between the 5 hosts (**8200 all-pairs is load-bearing: the followers' retry-join bootstrap challenge runs over 8200 — with 8200 blocked, followers stay `sealed: true` even though the seal on 8210 is reachable and healthy**); TCP 8210 on node 1 reachable from the other 4 (seal API); 8200 open to the office network **for the UI**; app VLANs reach the nodes on 8200 **via the VIP (primary door) and directly (307 redirect fallback — per-node `api_addr`)**; app VLAN → node 8201 denied (see `fortiadc.md` § firewall).
- A FortiADC VIP pool per `fortiadc.md` (HA pair already in place).
- One machine with `openssl` to generate the PKI (any admin workstation or bastion). The CA + cert SANs must include every node FQDN, the VIP FQDN, and the VIP IP — `generate-certs.sh` ships with that SAN list.

## Files

```
openbao-ha/
├── README.md              ← this runbook
├── RISK_ASSESSMENT.md     ← risk register + mitigations + overall verdict
├── fortiadc.md            ← front door: VIP pool, health checks, network
├── generate-certs.sh      ← CA + 6 server certs (SANs preset; parameterized via BAO_*)
├── ansible/               ← standalone Ansible deployment (export & run at work)
├── bao-seal/              → host node 1   (ports 8210/8211)
│   ├── docker-compose.yml
│   └── config/openbao.hcl
├── bao-01/                → node 1 (SEED node — no retry_join)
├── bao-02/ … bao-05/      → respective nodes (retry_join to all five)
│   ├── docker-compose.yml
│   ├── config/openbao.hcl
│   └── secrets/seal.env   ← BAO_TOKEN, filled in during step 4
├── monitoring/checkmk/    ← 5 check scripts + CheckMK implementation guide
├── backups/
│   ├── README.md          ← backup design, threat model, RPO/RTO
│   ├── hosts              ← host inventory (role|node_id|host|container)
│   └── scripts/
│       ├── openbao-backup.sh         (daily cron)
│       ├── openbao-restore-test.sh   (monthly drill, 3 phases)
│       └── openbao-unseal.sh         (interactive seal unseal — hidden input, on-call friendly)
└── playbooks/
    ├── restore-drill.md   ← monthly drill procedure + failure branches
    ├── backup-rotation.md ← quarterly backup ceremony
    └── failure-drills.md  ← F1–F8 operational failure drills
```

Each host's directory lands in `/opt/openbao-ha/<dir>`.

**Gotcha baked into these files (learned the hard way):**
- The image's default command is `server -dev` — the compose files pin `command: ["server"]`.
- The in-image `openbao` user is **uid 100, gid 1000**. Data dirs must be pre-created
  and owned by `100:1000`; config dirs chowned `100:1000` (keys are mode 600).
- All traffic is TLS on a local CA; the seal cert includes an `IP:127.0.0.1` SAN so
  the in-container CLI (`BAO_ADDR=https://127.0.0.1:8200`) verifies correctly.

## Step 0 — PKI

On your admin machine:

```bash
# 1. The node FQDNs + VIP FQDN are the script defaults; override any via the BAO_*
#    env vars (the Ansible PKI play passes these from the inventory).
# 2. Generate:
bash generate-certs.sh          # → openbao-ha/certs/
```

Distribute (as root or with sudo on each host):

```bash
scp -r openbao-ha/bao-0X/{docker-compose.yml,config} admin@ca-wpg-openbao-0X.richardson.ca:/opt/openbao-ha/bao-0X/
# then on each host, put the right certs into place and fix ownership:
scp openbao-ha/certs/ca.crt openbao-ha/certs/bao-0X.crt openbao-ha/certs/bao-0X.key \
    admin@ca-wpg-openbao-0X.richardson.ca:/opt/openbao-ha/bao-0X/config/
# on bao-01 also:
scp openbao-ha/certs/ca.crt openbao-ha/certs/bao-seal.crt openbao-ha/certs/bao-seal.key \
    admin@ca-wpg-openbao-01.richardson.ca:/opt/openbao-ha/bao-seal/config/
```

On **every host that gets containers** (bao-01 gets both):

```bash
for d in bao-01 bao-seal; do   # adjust per host — each host only has its own dirs
  sudo mkdir -p /opt/openbao-ha/$d/data
  sudo chown -R 100:1000 /opt/openbao-ha/$d/data /opt/openbao-ha/$d/config
done
```

(`chown` the config dir, not just the files: the private keys are mode 600 and must be
readable by the container's uid 100.)

## Step 1 — Start the seal node (host bao-01)

```bash
cd /opt/openbao-ha/bao-seal
docker compose up -d
docker exec openbao-seal bao status        # should show: Initialized false, Sealed true
```

## Step 2 — Initialize the seal node + transit key

```bash
cd /opt/openbao-ha/bao-seal
# Init: 5 Shamir shares, threshold 3. The JSON has unseal_keys_b64[] and root_token.
docker exec openbao-seal bao operator init -key-shares=5 -key-threshold=3 -format=json \
  | tee /root/seal-init.json
chmod 600 /root/seal-init.json
# Store the 5 shares in your password manager / split distribution.

# Unseal with any 3 of the 5 (no TTY available in docker exec — key goes as the argument):
python3 -c "import json; [print(k) for k in json.load(open('/root/seal-init.json'))['unseal_keys_b64'][:3]]" \
| while read -r key; do docker exec openbao-seal bao operator unseal "$key"; done
docker exec openbao-seal bao status        # Sealed: false

# Create a dedicated operator token to keep the root token out of day-to-day use:
ROOT=$(python3 -c "import json; print(json.load(open('/root/seal-init.json'))['root_token'])")
export BAO_TOKEN=$ROOT
docker exec -e BAO_TOKEN=$ROOT openbao-seal bao secrets enable transit
docker exec -e BAO_TOKEN=$ROOT openbao-seal bao write -f transit/keys/autounseal type=aes256-gcm96
# (defaults: exportable=false, deletion_allowed=false — leave them that way.)
```

## Step 3 — Scope the seal token and distribute it

The cluster nodes authenticate to the seal with a **restricted** token: orphan, periodic
(so OpenBao can renew it forever), encrypt/decrypt on exactly one key. Never use the
root token for this.

```bash
cat > /tmp/autounseal-policy.hcl <<'EOF'
path "transit/encrypt/autounseal" { capabilities = ["update"] }
path "transit/decrypt/autounseal" { capabilities = ["update"] }
EOF
docker cp /tmp/autounseal-policy.hcl openbao-seal:/tmp/autounseal-policy.hcl
docker exec -e BAO_TOKEN=$ROOT openbao-seal bao policy write autounseal /tmp/autounseal-policy.hcl
docker exec -e BAO_TOKEN=$ROOT openbao-seal bao token create -policy=autounseal -period=720h -orphan \
  -format=json | python3 -c "import json,sys; print(json.load(sys.stdin)['auth']['client_token'])" \
  > /root/seal-token.txt
chmod 600 /root/seal-token.txt

# Verify the token can encrypt but nothing else:
TK=$(cat /root/seal-token.txt)
docker exec -e BAO_TOKEN=$TK openbao-seal bao write transit/encrypt/autounseal plaintext=MTIz   # works
docker exec -e BAO_TOKEN=$TK openbao-seal bao secrets list                                       # permission denied (good)
```

Copy the token to **each of the five node hosts** (replace the placeholder):

```bash
# on each of bao-01 … bao-05:
cat > /opt/openbao-ha/bao-0X/secrets/seal.env <<'EOF'
BAO_TOKEN=s.<paste>
EOF
chmod 600 /opt/openbao-ha/bao-0X/secrets/seal.env
```

## Step 4 — Start the seed node (host bao-01)

`bao-01` is the **seed**: its config deliberately has no `retry_join`, so it
bootstraps the cluster.

```bash
cd /opt/openbao-ha/bao-01
docker compose up -d
docker exec openbao-01 bao status   # Sealed true is expected now (not yet initialized)
```

With transit auto-unseal, initialization returns **recovery keys only** — no unseal
keys. These are emergency-only (if the seal node or transit key is ever lost):

```bash
docker exec openbao-01 bao operator init -recovery-shares=5 -recovery-threshold=3 \
  -format=json | tee /root/cluster-init.json | \
  python3 -c "import json,sys; d=json.load(sys.stdin); print('\n'.join(d['recovery_keys_b64'])); print('ROOT TOKEN:', d['root_token'])"
chmod 600 /root/cluster-init.json
# The JSON keys are recovery_keys_b64[] and root_token (OpenBao 2.x naming).
# Keep the 5 recovery shares and the root token in your password manager.
```

Restart the seed so it auto-unseals through the seal node:

```bash
cd /opt/openbao-ha/bao-01
docker compose down && docker compose up -d
sleep 10
docker exec openbao-01 bao status   # Seal Type: transit, Sealed: false, HA Mode: active
```

## Step 5 — Start the remaining four nodes

On each of `bao-02` … `bao-05`:

```bash
cd /opt/openbao-ha/bao-0X
docker compose up -d
```

They auto-unseal (transit seal) and join via `retry_join` — no manual `bao operator
raft join` needed. Verify from any node:

```bash
ROOT=$(python3 -c "import json; print(json.load(open('/root/cluster-init.json'))['root_token'])")
docker exec -e BAO_TOKEN=$ROOT openbao-01 bao operator raft list-peers
# expect: 5 rows, all Voter=true, exactly one leader
for n in 01 02 03 04 05; do docker exec openbao-$n bao status | grep -E 'Sealed|HA Mode'; done
```

Smoke test (KV v2 — 2.x defaults to v1, so pass -version=2):

```bash
docker exec -e BAO_TOKEN=$ROOT openbao-01 bao secrets enable -path=kv/ -version=2 kv
docker exec -e BAO_TOKEN=$ROOT openbao-01 bao kv put -mount=kv hello world=hello
docker exec -e BAO_TOKEN=$ROOT openbao-01 bao kv get -mount=kv hello
```

## Verification drills (do these — this is the point of the PoC)

```bash
# 1. Leader failover: stop the leader's container; a new leader is elected in ~seconds.
#    (Check with: bao operator raft list-peers on any surviving node.)
cd /opt/openbao-ha/bao-01 && docker compose stop
sleep 15
docker exec -e BAO_TOKEN=$ROOT openbao-02 bao operator raft list-peers   # new leader elected

# 2. Two-node failure: with bao-01 already down, stop two more (3 of 5 up = quorum).
#    Reads AND writes must still work.
cd /opt/openbao-ha/bao-03 && docker compose stop
cd /opt/openbao-ha/bao-04 && docker compose stop
docker exec -e BAO_TOKEN=$ROOT openbao-02 bao kv put -mount=kv drill alive=yes   # succeeds

# 3. Restart everything; the seed comes back, auto-unseals, and rejoins as a follower
#    (it has local Raft data, so it does NOT re-bootstrap — retry_join is only for
#    empty/never-joined nodes).
cd /opt/openbao-ha/bao-01 && docker compose up -d
sleep 15
docker exec openbao-01 bao status | grep -E 'Sealed|HA Mode'   # sealed=false, standby
```

⚠️ Stopping a **third** node at this point kills quorum (2 of 5 < 3) — the cluster goes
down. That's the spec, not a bug: 5 nodes tolerate exactly 2 failures.

## Day-to-day operations

### Backups (the important one: the seal node)

- **Seal node = root of trust.** Its data dir contains the transit key. Back it up
  off-host on a schedule: `sudo tar czf /var/backups/bao-seal-$(date +%F).tar.gz -C /opt/openbao-ha bao-seal/data`
  (or `docker exec openbao-seal bao operator snapshot -file=/openbao/file/snapshot.bao`
  and copy the file off-box).
- **Cluster:** weekly snapshot on any node: `docker exec openbao bao operator snapshot -file=/openbao/file/snap-$(date +%F).bao`, copy off-box. Restore: `bao operator snapshot restore -file=...`.

### Seal node reboot (the one manual step)

After any reboot of host bao-01 the seal container starts **sealed**. Cluster nodes that
try to start while the seal is sealed simply keep retrying and come up as soon as it's
unsealed.

**Primary method — the unseal script** (copy `backups/scripts/openbao-unseal.sh` to the
seal host during initial setup, e.g. `/opt/openbao-ha/unseal.sh`). It's written for the
on-call engineer: it waits for the API, shows the current unseal progress, prompts for
each share with hidden input, verifies progress after every share, and re-prompts on a
bad share:

```bash
sudo bash /opt/openbao-ha/unseal.sh        # container openbao-seal, any 3 of the 5 shares
# or, for a cluster node (seal lost — use that node's recovery shares):
sudo bash /opt/openbao-ha/unseal.sh openbao 3
```

Shares are typed at the prompt (`read -s`), so they never land in bash history, and are
delivered to `bao operator unseal` through a pseudo-terminal (`script` + `docker exec -it`),
so they don't appear in `ps` on the host. The script exits 0 only after it has confirmed
via `bao status` that the container is actually unsealed.

**Fallback — the traditional loop** (only if the script isn't on the box):

```bash
cd /opt/openbao-ha/bao-seal && docker compose up -d    # if the container isn't running yet
for i in 1 2 3; do   # any 3 of the 5 stored shares
  docker exec openbao-seal bao operator unseal <share $i>
done
```

> **Warnings for the fallback (why the script exists):**
> - There is no prompt on this path — no TTY is allocated to `docker exec`, so the share
>   must be a **command-line argument**: it is written to the shell's command history and
>   is visible in `ps` on the host for the duration of the call. Run it from a private
>   TTY with history disabled (`HISTFILE=/dev/null` before starting the shell) — never in
>   a shared terminal, screen/tmux session, or anywhere that logs keystrokes.
> - A wrong share is rejected silently by progress (re-check with `docker exec
>   openbao-seal bao status` — look for `Unseal Progress`); you still owe 3 valid shares.
> - Don't paste shares into chat, tickets, or pastebin — even temporarily.

### Token rotation (seal token)

Create a new orphan periodic token with the `autounseal` policy on the seal node, push
`seal.env` to the five hosts (one file per host), then `docker compose restart` each
node **one at a time** (or all at once — it's a 30-second read-only cutover; do one at
a time for the audit trail). Revoke the old token on the seal node when done:
`bao token revoke <old>` — revoking the *active* seal token is also your emergency stop
for the cluster.

### Certificate rotation

Certs are 825-day here. Re-run `generate-certs.sh` (same CA), redistribute per node,
`docker compose restart` per node one at a time. The CA itself is 10-year.

### Upgrading OpenBao

Rolling: on one node, `docker compose pull && docker compose up -d` (or edit the pinned
tag), verify it rejoins as voter, move to the next. **Never stop 2+ cluster nodes
simultaneously**, and keep the seal node's version compatible (it only exposes transit
encrypt/decrypt, so it can usually stay as-is). Bump the image tag in **all six**
compose files; after the first successful node, note the digest for pinning.

## Monitoring (CheckMK)

`monitoring/checkmk/` ships five check scripts — plain bash, CheckMK-native contract
(one line + exit code 0/1/2/3 + optional perfdata) — with a full setup guide in
`monitoring/checkmk/README.md`. Summary:

| Check | Where it runs | What it catches |
|---|---|---|
| `check_openbao_cluster.sh` | bastion/ops VM (reaches all FQDNs + seal + VIP) | quorum, missing leader, **sealed cluster nodes**, **seal node down or sealed**, VIP down, cert expiry |
| `check_openbao_node.sh` | each OpenBao VM (agent) | container down, local sealed state, local cert expiry, data-disk full |
| `check_openbao_e2e_probe.sh` | probe vApp in the app VLAN | the whole front door: DNS → VIP → LB pool → TLS/SAN → auth → real secret read |
| `check_fortiadc_pool.sh` | CheckMK server or bastion | LB pool members up/down, below-quorum at the LB |
| `check_openbao_backups.sh` | host with the backup target mounted | snapshot freshness, **restore drill overdue** |

**Setup:** one-time CA distribution + probe vApp + read-only probe token (all in the
guide, §One-time setup), then implement one of two patterns:

- **Pattern A (recommended):** CheckMK agent on the 5 node VMs, the bastion, and the probe
  vApp; each check script lands in the agent's `lib/local/` directory and is picked up
  automatically as a custom agent check. The cluster-wide check runs *on the bastion's
  agent* — one host gives the whole-cluster view.
- **Pattern B:** agentless SSH host definitions from the CheckMK server for the
  bastion/probe/backup-host checks; the 5 node VMs still run their local check via agent.

Route **CRIT** on `check_openbao_cluster`, `check_openbao_e2e_probe`, and
`check_openbao_backups` to the on-call channel; WARN to the team channel. The
drill-overdue CRIT in the backups check is a deliberate *process* alarm — it means the
risk program lapsed, so it's page-worthy.

### The check that matters most: seal node state

The seal node is the root of auto-unseal (transit). While it is **sealed**, the running
cluster keeps serving — but the system **cannot tolerate any node restart or reboot**:
every node that (re)boots stays sealed until the seal is unsealed, and any node that
retries its auto-unseal in that window is blocked. `check_openbao_cluster.sh` reports:

- `WARN - … seal(<fqdn> unreachable — cluster nodes cannot auto-unseal on restart)` —
  the seal host or container is down. Start the seal container, then unseal it.
- `CRIT - … seal(<fqdn> sealed — unseal with 3 Shamir shares before ANY cluster node restarts)`
  — **page on-call now.** First action: run the unseal script on the seal host
  (§Seal node reboot). Until the seal is unsealed: no scheduled node reboots, no
  rolling upgrades, no LB failover drills — anything that restarts a cluster node will
  strand it sealed.

Treat per-node `(sealed)` pages the same: check the seal **first** — the large majority
of node-sealed pages are a sealed or unreachable seal, not a node fault. The node check
on each VM independently reports its local sealed state, so a node-only page (all
bastion-side checks green) is the real "node problem" case.

## Recovery procedures

### Non-seed node (bao-02…05) with lost/corrupt data dir

1. On a live node: `bao operator raft list-peers` — confirm the node is still a voter.
2. `bao operator raft remove-peer bao-0X` (needs quorum — fine with 4+ up).
3. On the failed host: wipe `/opt/openbao-ha/bao-0X/data`, recreate + chown `100:1000`.
4. `docker compose up -d` — it auto-unseals and re-joins via `retry_join` (its config
   lists all five addresses, so it finds whichever leader is up).
5. Verify: 5 voters, node `State: follower`, `Voter: true`.

### Seed node (bao-01) with lost data dir

The seed has **no** `retry_join`, so with an empty data dir it would self-bootstrap a
*second* cluster — never let that happen.

1. On a live node (quorum intact): `bao operator raft remove-peer bao-01`.
2. Wipe `/opt/openbao-ha/bao-01/data`, recreate + chown `100:1000`.
3. **Temporarily add a `retry_join` block to `bao-01/config/openbao.hcl`** pointing at
   any of the other four (copy one from another node's config, keep `node_id = "bao-01"`),
   then `docker compose up -d`.
4. It joins as a voter; verify 5 voters.
5. Remove the `retry_join` block again (seed discipline) and restart.

If **quorum is gone** when you need to remove a peer (e.g., 2 nodes already dead and
the 3rd's disk fails): start a live node with `-recovery-mode` using recovery keys
(3 of 5) to repair peer membership, then rejoin the rest. Document this drill before
you need it.

### Seal node lost entirely (no backup)

Recovery keys (3 of 5) unseal cluster nodes in recovery mode; you then re-initialize
the seal node and migrate the seal (OpenBao "seal migration"). This is data-availability
work, not a 5-minute fix — which is exactly why the seal data dir backup in the
day-to-day section is non-negotiable.

## Troubleshooting (observed during validation)

| Symptom | Cause / fix |
|---|---|
| Container crash-looping, `bind: address already in use` on 8200 | Missing `command: ["server"]` — default image command is dev mode, which double-binds 8200. |
| Crash-looping, `permission denied` on `…/data` or `…key` | Data dir not owned by uid 100 / config dir not chowned `100:1000` (keys are 600). |
| `x509: cannot validate certificate for 127.0.0.1` | Cert lacks `IP:127.0.0.1` SAN (needed for the in-container CLI). |
| Node stays `Sealed: true` after start | Seal node down or still sealed; or `seal.env` missing/empty `BAO_TOKEN`. Node keeps retrying — fix the seal, it recovers. |
| `permission denied` on `transit/encrypt/autounseal` | Seal token not orphan+periodic, wrong policy, or revoked. Recreate per step 3. |
| Follower never appears in `list-peers` | Check 8200/8201 firewall between the hosts; `docker logs openbao-0X | grep -i join`. |
| Node boots into a *second* cluster | An empty-data node without `retry_join` self-bootstraps. See seed-loss procedure above. |

## The operational program (this is the part that keeps it a good idea)

The deployment above is the easy part. What makes self-hosted OpenBao
defensible over a commercial service is the standing program around it —
all of it lives in this repo:

| Cadence | What | Where |
|---|---|---|
| Continuous | 5 CheckMK checks: cluster/quorum, per-node, **e2e synthetic secret read from the app VLAN**, ADC pool state, backup+drill freshness | `monitoring/checkmk/` |
| Daily (cron) | `openbao-backup.sh` — cluster + seal snapshots off-box, manifest, retention | `backups/` |
| Monthly | `openbao-restore-test.sh` — the 3-phase restore drill (snapshot round-trip, node rebuild, seal rebuild) | `playbooks/restore-drill.md` |
| Quarterly | Backup rotation ceremony + failure-drill suite F1–F5 | `playbooks/backup-rotation.md`, `playbooks/failure-drills.md` |
| Semi-annual | Heavy drills F6–F8 (incl. full cluster rebuild from snapshot on staging hosts) | `playbooks/failure-drills.md` |
| 6-monthly | Re-score `RISK_ASSESSMENT.md` with the drill log attached | `RISK_ASSESSMENT.md` |

The e2e probe is the single most important check: it runs from the app
VLAN through DNS → VIP → FortiADC pool → TLS/SAN → auth → a real secret
read, so it fails if *any* layer of the front door breaks — including a
cert rotation that forgot the VIP SAN.

## Rollback to single-node / off-ramp

If this PoC disappoints you: the same compose files minus `retry_join`/`seal` stanzas
(plus `seal "transit"` removed → Shamir) give you a 1-node OpenBao in minutes. Data
migration off: `bao operator snapshot` on the leader + `bao kv export`-style per-path
reads if you need raw secrets.
