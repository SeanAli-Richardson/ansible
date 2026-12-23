# OpenBao HA — standalone Ansible project

A self-contained Ansible project that deploys the 5-node OpenBao HA cluster
(integrated Raft + transit auto-unseal seal node) described in `../README.md`.
It is designed to be **exported from Gitea and run on your work system** with
nothing more than Ansible installed.

## Design guarantees (important)

- **Standalone.** No Galaxy collections, no external role paths, no references
  to any remote (Gitea, the home lab, or anything else). It uses only
  `ansible.builtin.*` modules and pulls nothing at runtime.
- **One-way.** It reaches the five node hosts over SSH only. Nothing in it
  calls back to the repo or any lab system.
- **Source of truth = templates.** The per-node `openbao.hcl` and
  `docker-compose.yml` are generated from `roles/*/templates/`. The static
  `../bao-0X/` files in the repo are the manual/reference copies.
- **Secret hygiene.** The seal shares, root token, and cluster recovery keys
  are written to `0600` files on the node hosts and never printed to the
  Ansible log (`no_log`). The scoped seal token is moved as a `0600` file
  (fetch → copy), not through Ansible variables.

## What you need on the work system

- Ansible (tested against `ansible-core 2.20`; the project uses only built-in
  modules, so any reasonably current 2.x works).
- `openssl` on the controller (for the PKI play).
- SSH reachability to the five node hosts.
- On each node: `python3` (SLES 15 SP7 ships it) and Docker Engine +
  Compose v2 — or enable `openbao.install_docker` (see below).

## Quick start

```bash
# 1. From Gitea: download the repo as a zip/tar.gz (or git clone), unpack.
# 2. From the ansible/ directory:
cd ansible

# 3. (Optional) adjust inventory/inventory.yaml + inventory/group_vars/all.yaml
#    - ansible_user        your fleet SSH user (default: root; become -> root)
#    - openbao.vip_ip      set once the FortiADC VIP is assigned (currently "")

# 4. Full deploy (initial). Runs PKI -> provision -> seal init -> seed ->
#    join -> verify.
ansible-playbook -i inventory/inventory.yaml plays/deploy.yaml
```

## Plays

| Play | What it does | Notes |
|---|---|---|
| `plays/pki.yaml` | Generate CA + per-node + seal certs **on the controller** | Regenerates keys; run for initial + rotation. Certs land in `ansible/certs/`. |
| `plays/provision.yaml` | Per node: dirs, templated `openbao.hcl` + compose, certs, compose validation | Idempotent. Also provisions the seal dir on the seal host. |
| `plays/seal_init.yaml` | One-time: seal init (Shamir 5/3), transit key, scoped token → `seal.env` | Refuses to re-init. Writes shares/token to `0600` files on the seal host. |
| `plays/cluster_seed.yaml` | One-time: bootstrap the seed, init the cluster, restart → auto-unseal | Refuses to re-init. Recovery keys → `0600` file on the seed. |
| `plays/cluster_join.yaml` | Start the 4 followers; they auto-unseal + `retry_join` | Idempotent-ish. |
| `plays/verify.yaml` | Safe checks: all unsealed, 5 voters, KV smoke | No containers stopped. |
| `plays/deploy.yaml` | All of the above, in order | The normal entry point. |

Re-running `deploy.yaml` will **not** re-initialize an existing cluster — the
init plays detect an initialized seal/seed and stop. To re-provision config
and certs after a variable change, run just `plays/provision.yaml`.

## The FortiADC VIP (still undetermined)

The node hostnames/IPs are fixed, but the **VIP IP is not assigned yet**.
- The VIP **FQDN** (`openbao.richardson.ca`) is used in the cert SANs and
  monitoring, and is already set. It is **not** the node `api_addr`: each node's
  `api_addr` is its own FQDN (per-node `api_addr`; the 307-redirect fallback
  targets the leader's FQDN — see `../../fortiadc.md`).
- The VIP **IP** (`openbao.vip_ip`) defaults to `""`. Until it is set, the
  PKI play generates certs **without** the VIP IP SAN (a warning is printed).
  That is fine: clients connect to the VIP *by name*, so the FQDN SAN is what
  TLS verification needs.
- When the FortiADC VIP IP is assigned (it will be in `172.16.20.0/24`):
  1. set `openbao.vip_ip` in `inventory/group_vars/all.yaml`;
  2. re-run `plays/pki.yaml`;
  3. distribute the new certs (`plays/provision.yaml`) and rolling-restart the
     nodes (README: certificate rotation).

## Docker on the SLES 15 SP7 nodes

By default `openbao.install_docker: false`, so `provision.yaml` **checks** for
Docker + Compose v2 and aborts with a clear message if they're missing. Two
ways forward:
- Pre-install Docker/Compose via your SUSE Manager channel / preferred repo
  (recommended for a managed fleet), then just run the plays.
- Or set `openbao.install_docker: true` and a correct
  `openbao.docker_install_cmd` in `group_vars/all.yaml`.

## Day-2 / operational

- **Backups + restore drill, failure drills, CheckMK checks:** the existing
  `../backups/`, `../playbooks/`, and `../monitoring/checkmk/` directories are
  unchanged and remain the operational program. This Ansible project covers the
  *deployment*; it does not replace the backup/monitoring program.
- **Destructive verification drills** (leader failover, 2-node loss, full
  restart) are intentionally left as the manual runbook in `../README.md`
  ("Verification drills") — they stop containers and should be run on purpose
  in a maintenance window, not as part of an automated deploy.

## Layout

```
ansible/
├── ansible.cfg              # standalone config (no external role/collection paths)
├── inventory/
│   ├── inventory.yaml       # 5 nodes + seal + seed/nonseed groups
│   └── group_vars/all.yaml  # shared vars (VIP TBD, ports, paths, toggles)
├── plays/
│   ├── pki.yaml
│   ├── provision.yaml
│   ├── seal_init.yaml
│   ├── cluster_seed.yaml
│   ├── cluster_join.yaml
│   ├── verify.yaml
│   └── deploy.yaml          # top-level entry point
└── roles/
    ├── openbao_pki/         # controller-side PKI generation
    ├── openbao_node/        # per-node config/compose/certs (templates are canonical)
    └── openbao_seal/        # seal container config/compose/certs
```
