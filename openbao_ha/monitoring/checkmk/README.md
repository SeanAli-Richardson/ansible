# CheckMK Monitoring for the OpenBao HA Cluster

Five scripts, each a plain `bash` file that prints one line and exits
`0/1/2/3` (OK/WARN/CRIT/UNKNOWN) — the CheckMK native check contract, so they
run via agent, agentless SSH, or as plain cron+notification if you prefer.

| Script | Where it runs | What it catches | Suggested interval |
|---|---|---|---|
| `check_openbao_cluster.sh` | bastion/ops VM (reaches all FQDNs + seal + VIP) | quorum, missing leader, sealed node, seal-node down/sealed, VIP down, cert expiry | 1 min |
| `check_openbao_node.sh` | each OpenBao VM (agent) | container down, local sealed state, local cert expiry, data-disk full, (on seal host) seal container | 1–2 min |
| `check_openbao_e2e_probe.sh` | **vApp in the app VLAN** | DNS + VIP + FortiADC pool + TLS/SAN + auth + real secret read — the whole front door | 1 min |
| `check_fortiadc_pool.sh` | CheckMK server or bastion (reaches ADC mgmt IP) | pool members up/down, no-UP-window, below-quorum at the LB | 1 min |
| `check_openbao_backups.sh` | host with the backup target mounted (or backup server) | seal/cluster snapshot freshness, **restore drill overdue** | 15 min |

## One-time setup

1. **CA distribution.** Copy the cluster CA (`certs/ca.crt` from a
   `generate-certs.sh` run — the CA outlives individual certs) to:
   - `/opt/openbao-ha/monitoring/openbao-ca.crt` on the bastion,
   - `/opt/openbao-probe/ca.crt` on the app-VLAN probe vApp,
   - each OpenBao VM (for the agent check).
   All `0640`, root-owned.
2. **Probe vApp (app VLAN).** A small VM/container in the same VLAN as your
   critical applications — the probe must share their path to the VIP. Drop
   `check_openbao_e2e_probe.sh` + CA + token file there. The probe must also
   resolve and reach the five node FQDNs on 8200: with per-node `api_addr`,
   the 307 redirect fallback (leader-election window) lands on a node FQDN,
   and the probe's `curl -L` follows it.
3. **Probe token (in the cluster, on the leader):**
   ```bash
   cat > /tmp/probe-policy.hcl <<'EOF'
   path "probe/data/monitoring" { capabilities = ["read"] }
   path "probe/metadata/monitoring" { capabilities = ["read"] }
   EOF
   docker cp /tmp/probe-policy.hcl openbao:/tmp/probe-policy.hcl
   bao policy write probe /tmp/probe-policy.hcl          # via root token, on a live node
   bao token create -policy=probe -period=720h -orphan   # → store in /opt/openbao-probe/probe-token (0600)
   ```
   Then seed the probe path once: `bao kv put -mount=probe monitoring check=openbao-e2e-ok`
   (KV v2 engine at `probe/`; the probe reads API path `probe/data/monitoring`).
   This token is read-only on one path — its compromise is harmless, but
   rotate it yearly anyway.
4. **FortiADC API user.** Read-only account on the FortiADC (System → users,
   read-all policy), token into `/opt/checkmk/openbao/fortiadc-token` (0600)
   on the CheckMK server. Verify the API shape once by hand
   (`curl -H "Authorization: Bearer $TK" $ADC/api/v2/monitor/pool/openbao`)
   and tweak the parser in `check_fortiadc_pool.sh` if your version's field
   names differ — it's a 5-line python block.
5. **Backup target.** Mount/point `check_openbao_backups.sh` at the backup
   root (default `/mnt/backups/openbao`, layout: `seal/`, `cluster/`,
   `drill/reports/` — see `backups/README.md`).
6. **Config env (optional):** every script reads `BAO_*` overrides; the
   defaults already match `fortiadc.md`'s naming, so most sites run them
   unmodified.

## Implementing in CheckMK

Pick one of the two standard patterns:

### Pattern A — CheckMK agent (recommended for the 5 node VMs)

1. Install the CheckMK agent on the 5 OpenBao VMs + bastion + probe vApp
   (standard `cmk-agent` package; agentless via SSH is equally fine if your
   shop prefers it).
2. Deploy `check_openbao_node.sh` to every OpenBao VM:
   `/opt/checkmk/lib/local/check_openbao_node.sh` (agent) — the agent picks up
   any `check_*` executable in that dir automatically. Set `BAO_NODE_DIR`
   per-VM in a `check_local.conf`-style env file or bake it into the script
   copy (one line each).
3. Deploy the bastion scripts (`check_openbao_cluster.sh`) to the bastion's
   same local dir — the agent then runs them *on the bastion*, which is what
   we want (one host does the whole-cluster view).
4. Probe vApp: agent + `check_openbao_e2e_probe.sh` in its local dir.
5. `check_fortiadc_pool.sh` + `check_openbao_backups.sh`: agent on the
   CheckMK server's monitored host, or agentless SSH host definitions from
   the CheckMK server.
6. In the WATO/GUI: the checks appear as custom agent checks
   (`check_openbao_*`); enable them per host group (create an `openbao` host
   group), add the CheckMK server/bastion/probe hosts as normal.
7. **Notifications:** route CRIT on `check_openbao_cluster`,
   `check_openbao_e2e_probe`, and `check_openbao_backups` to the on-call
   channel; WARN to the team channel. The drill-overdue CRIT in
   `check_openbao_backups` is deliberately a *process* alarm — page-worthy,
   because it means the risk program lapsed.

### Pattern B — agentless from the CheckMK server (fewer moving parts)

Define the bastion, probe vApp, and backup server as **SSH-checked hosts**
(SSH host check + "Execute script" per check) in the GUI. Use when the
CheckMK server can reach those management IPs; the 5 OpenBao VMs themselves
stay agent-checked (their local checks are the ones that need to be local).

## Alert semantics (what a page means)

| Page | First action |
|---|---|
| `CRIT - … n(sealed)` on a cluster node | Check the seal node check first — 90% of node-sealed pages are a sealed/unreachable seal, not a node problem. Unseal the seal (3 shares), the node recovers on its next restart or API-triggered unseal attempt. |
| `CRIT - seal(… sealed …)` | Manual unseal now: run `backups/scripts/openbao-unseal.sh` on the seal host (primary — hidden input, no history/ps exposure); fallback is the traditional loop in README §Seal node reboot. Nobody needs to *do* anything to the running cluster — this is about the next restart, so nothing should restart until it's done. |
| `CRIT - VIP(… unreachable …)` | Front door: `check_fortiadc_pool` + `check_openbao_e2e_probe` output tell you which layer (DNS / pair / pool / cert). `fortiadc.md` has the fallback paths. |
| `CRIT - … healthy 2/5 …` | Quorum gone: cluster is down. Stop the bleeding first (what died?), then rebuild per `README.md` §Recovery. |
| `CRIT - drill(last successful restore drill …)` | Run `backups/scripts/openbao-restore-test.sh` in a maintenance window; two overdue months in a row = risk review (RISK_ASSESSMENT §7). |

## Adding your own

Any new check: same contract (one line + exit code + optional `| perfdata`).
Suggested later additions: `raft index lag` (per-node committed index vs
leader — perfdata, no alerts until you've seen the baseline), and
`seal-token expiry` (the seal token is 720h periodic; the server renews it,
but a `bao token lookup` age check is cheap insurance).
