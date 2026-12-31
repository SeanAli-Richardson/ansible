# Netbox + Traefik deployment (ca-wpg-ipam)

Deploys Netbox behind a Traefik ingress on `ca-wpg-ipam` (172.16.64.101)
and moves the existing phpIPAM stack behind the same ingress on
`ca-wpg-ipam-old.richardson.ca`. Both hostnames get Let's Encrypt
certificates via ACME DNS-01 challenges using the Cloudflare API.

| Service | Image | Notes |
|---|---|---|
| Netbox | `netboxcommunity/netbox:v4.7.8` | web app + RQ worker, Granian on 8080 |
| Traefik | `traefik:v3.8.3` | owns host 80/443, Cloudflare DNS-01 resolver |
| PostgreSQL | `postgres:16-alpine` | Netbox only |
| Redis | `redis:7` | password-protected, db 0 (cache) + db 1 (sessions) |
| phpIPAM | `.../phpipam:1.7.5-phpfix` (harbor) | existing stack, re-pointed at the ingress |

Endpoints after the deploy:

- Netbox: `https://ca-wpg-ipam.richardson.ca`
- phpIPAM: `https://ca-wpg-ipam-old.richardson.ca`

## What the playbook does

`plays/deploy.yaml` runs on the control node against `ipam_target`
(`ca-wpg-ipam`, user `sali-adm`, `become: true`). In order it:

1. **Preflight** - docker, compose plugin, curl/openssl/python3, and DNS
   for the OpenBao and both web hostnames.
2. **CA trust** - installs `ca.crt` (the OpenBao internal CA) into
   `/etc/pki/trust/anchors/` and runs `update-ca-certificates`.
3. **Cloudflare token** - creates `/opt/netbox` (root:root 0750), then
   fetches the Cloudflare API token from OpenBao
   (`kv/data/infrastructure/ca-wpg-ipam/cloudflare`, key
   `cloudflare_api_token`) using the short-lived handoff token. The
   handoff token is passed to the target only as a task environment
   variable (never argv) and is not persisted on the target. The result
   is written to `/opt/netbox/traefik.env` (root:root 0600) as
   `CF_DNS_API_TOKEN`.
4. **Netbox secrets** - first run only: generates
   `/opt/netbox/netbox.env` (root:root 0600) with a random `SECRET_KEY`
   (96 hex chars), `API_TOKEN_PEPPER_1`, a random Postgres password
   (shared by the Netbox app and the Postgres container init), a random
   Redis password, `ALLOWED_HOSTS`, and the `DB_*` / `REDIS_*` /
   `REDIS_CACHE_*` wiring. Not regenerated on re-runs: rotating these
   would invalidate the database and Django state.
5. **Config files** - writes `/opt/netbox/traefik.yml` (install/static
   Traefik config: entrypoints, docker + file providers, ACME resolver
   `le` with DNS-01 via Cloudflare, ACME email
   `sean.ali@richardson.ca`), `/opt/netbox/traefik-dynamic.yml`
   (routing config loaded by the file provider: :80 redirects to
   HTTPS) and `/opt/netbox/compose.yaml` (Traefik + netbox +
   netbox-worker + postgres + redis on the shared `ipam_net` network;
   Netbox is exposed to Traefik via docker labels only, no published
   ports). `compose.yaml` is validated with `docker compose config`.
6. **phpIPAM cutover** - in `/home/containers/docker/phpipam`:
   - backs up `docker-compose.yaml` and `nginx/default.conf` to
     timestamped `.bak` files (a fresh stamp per run; never read the
     `.env`),
   - rewrites the compose file: drops the published 80/443 ports, adds
     the Traefik labels (router `Host(ca-wpg-ipam-old.richardson.ca)`,
     websecure entrypoint, `le` resolver, upstream port 80) and joins
     the nginx container to `ipam_net` (external),
   - rewrites `nginx/default.conf`: a plain-HTTP server for the
     `-old` hostname with the same CodeIgniter front-controller routing
     as the old :443 block, plus `X-Forwarded-Proto` pass-through so
     CodeIgniter generates `https://` URLs,
   - validates with `docker compose config`, ensures the `ipam_net`
     network exists (the phpIPAM compose references it as external),
     then `docker compose up -d` - this recreates nginx without
     published ports, releasing host 80/443.
7. **Netbox + Traefik** - `docker compose pull` in `/opt/netbox`, then
   `docker compose up -d`. Traefik takes over host 80/443; the first
   HTTPS hit to each hostname triggers the Let's Encrypt DNS-01
   issuance, so the play polls `https://ca-wpg-ipam.../login/`
   (Netbox 4.7 answers 403 to anonymous `/api/status/`) and the
    `-old` hostname until both respond.
8. **Diagnostics** - prints `docker ps` and the Traefik log tail.

Expected phpIPAM downtime: a few seconds while nginx is recreated, plus
up to a couple of minutes while its certificate is issued.

## Prerequisites

- This repo checked out on the control node (Ansible 2.9+, core
  modules only; tested on 2.9.27).
- The control node's `sali-adm` SSH key authorized for `sali-adm` on
  `ca-wpg-ipam.richardson.ca`; passwordless sudo on the target (the
  play escalates).
- `openbao-access-token-handoff-file` in this directory: the full JSON
  output of `bao token create -policy=netbox-ca-wpg-ipam -period=180d
  -orphan -format=json` (the client token lives at
  `auth.client_token`). Least-privilege by policy (read on exactly one
  KV path). **Temporary: delete after the first successful deploy.**
- `ca.crt` in this directory: the OpenBao internal CA certificate.
- The OpenBao KV secret is live:
  `kv/data/infrastructure/ca-wpg-ipam/cloudflare` with key
  `cloudflare_api_token` (a Cloudflare API token that can create
  `_acme-challenge` TXT records in the zone).
- Target host: SLES 15-SP7, Docker 29.x with the Compose v5 plugin,
  `/usr/sbin/update-ca-certificates`, `curl`, `openssl`, `python3`.
  Internal DNS must resolve both web hostnames to 172.16.64.101.
- The phpIPAM stack running at `/home/containers/docker/phpipam`
  (its `.env` is never read or echoed by the play).

## How to run

Run from a shell where the key is already loaded in the ssh-agent
(e.g. after `eval $(ssh-agent -s)` + `ssh-add`, which export
`SSH_AUTH_SOCK` in that shell):

```bash
cd /home/sali-adm/source/ansible/netbox
ansible-playbook -i inventory/inventory.yaml plays/deploy.yaml
```

If the agent was started in a different session (so `SSH_AUTH_SOCK` is
not set in the current shell), point at its socket first, e.g.
`export SSH_AUTH_SOCK=/tmp/ssh-XXXXXX/agent.PID`, and verify with
`ssh-add -l`.

The play is safe to re-run: `netbox.env` is only generated when absent,
the compose files are re-rendered idempotently, and `docker compose
up -d` is a no-op for unchanged services. Re-runs create a new
timestamped phpIPAM backup pair and re-fetch the Cloudflare token.

## After the playbook runs

1. **Create the Netbox admin user** (the play sets
   `SKIP_SUPERUSER=true`):

   ```bash
   sudo docker compose -f /opt/netbox/compose.yaml exec netbox \
     /opt/netbox/netbox/manage.py createsuperuser
   ```

2. **Verify in a browser**:
   - `https://ca-wpg-ipam.richardson.ca` shows the Netbox login and the
     certificate is a Let's Encrypt one;
   - `https://ca-wpg-ipam-old.richardson.ca` shows phpIPAM. Exercise a
     few pages (login, an IPAM object) and check that links and
     redirects use `https://` - that is the `X-Forwarded-Proto`
     pass-through working.

3. **Delete the handoff token** (it is a 180-day orphan token; if you
   forget, it simply expires):

   ```bash
   # optionally revoke it from OpenBao first, using the root token:
   #   bao token revoke <accessor>   # accessor is in the handoff file
   rm /home/sali-adm/source/ansible/netbox/openbao-access-token-handoff-file
   ```

4. **Optional, later**: move the images to the internal harbor and
   update `compose.yaml` / the play templates to match.

## Rollback (phpIPAM)

The original phpIPAM files are on the target, not in this repo:

```bash
# on ca-wpg-ipam (newest stamp wins):
ls /home/containers/docker/phpipam/*.bak-* /home/containers/docker/phpipam/nginx/*.bak-*
cp /home/containers/docker/phpipam/docker-compose.yaml.bak-<stamp> \
   /home/containers/docker/phpipam/docker-compose.yaml
cp /home/containers/docker/phpipam/nginx/default.conf.bak-<stamp> \
   /home/containers/docker/phpipam/nginx/default.conf
cd /home/containers/docker/phpipam
sudo docker compose up -d   # republishes 80/443 with the old richardson.ca cert
```

Netbox/Traefik can be stopped separately with
`sudo docker compose -f /opt/netbox/compose.yaml down`. The `ipam_net`
network is declared external in both compose files, so neither `down`
will remove it.

## Project layout

```
netbox/
  .gitignore                              # excludes the handoff token + any *.env
  ca.crt                                  # OpenBao internal CA (public)
  openbao-access-token-handoff-file       # LIVE 180d token - git-ignored, delete post-deploy
  inventory/inventory.yaml                # ipam_target group
  policy/netbox-ca-wpg-ipam.hcl           # reference copy of the handoff policy
  plays/deploy.yaml                       # the deploy play
  templates/netbox-compose.yaml.j2        # /opt/netbox/compose.yaml
  templates/traefik.yml.j2                # /opt/netbox/traefik.yml
  templates/traefik-dynamic.yml.j2        # /opt/netbox/traefik-dynamic.yml
  templates/phpipam-compose.yaml.j2       # /home/containers/docker/phpipam/docker-compose.yaml
  templates/phpipam-default.conf.j2       # /home/containers/docker/phpipam/nginx/default.conf
```

On the target, `/opt/netbox` holds `compose.yaml`, `traefik.yml`,
`traefik-dynamic.yml`, `netbox.env` (0600) and `traefik.env` (0600);
docker state lives in the named volumes of the `netbox` compose
project.
