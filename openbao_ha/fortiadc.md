# FortiADC Front Door — openbao.richardson.ca

OpenBao cluster's front door. One stable VIP for all users and applications; the
FortiADC HA pair in front of the five-node pool; no TLS termination at the ADC
(L4 pass-through — the ADC never touches key material).

| Name | Address | Role |
|---|---|---|
| `openbao.richardson.ca` | TBD — assigned on the FortiADC (node subnet `172.16.20.0/24`) | VIP on FortiADC HA pair |
| `ca-wpg-openbao-01.richardson.ca` | `172.16.20.124` | OpenBao node 1 (Raft seed, seal-node host) |
| `ca-wpg-openbao-02.richardson.ca` | `172.16.20.125` | OpenBao node 2 |
| `ca-wpg-openbao-03.richardson.ca` | `172.16.20.126` | OpenBao node 3 |
| `ca-wpg-openbao-04.richardson.ca` | `172.16.20.127` | OpenBao node 4 |
| `ca-wpg-openbao-05.richardson.ca` | `172.16.20.128` | OpenBao node 5 |

## Why L4 pass-through (and not TLS termination)

- Clients connect to the VIP **by name** (`openbao.richardson.ca`) and TLS-verify
  end-to-end. The backend node's certificate therefore carries the VIP name and VIP
  IP as SANs — see `generate-certs.sh`. This is the single most common mistake in
  this design; the end-to-end probe in `monitoring/checkmk/` will catch it.
  (The certs also carry each node's own FQDN, which is the 307-redirect target —
  see the next section.)
- No certificate lifecycle on the ADC; no ADC-held private keys.
- The standby-forwarding hop (client → standby → leader) happens inside the
  cluster and stays invisible to clients.

## Why per-node `api_addr` (and not the VIP)

Each node's `api_addr` is **its own FQDN**, not the VIP. `api_addr` is the
address a standby 307-redirects a client to when it cannot forward the request
internally (e.g. during leader election, before the new leader is advertised).
With per-node addresses that redirect lands directly on the leader.

Accepted trade-offs:

- App VLANs must reach the node FQDNs on 8200 (DNS + firewall) for the
  redirect to work — see the firewall matrix below.
- The redirect path no longer depends on the ADC/VIP being healthy, which
  matters exactly when they are the thing that is failing.
- The node certs already carry each node FQDN as a SAN (in addition to the
  VIP FQDN), so TLS still verifies end-to-end on the redirect target.

## Pool specification

- **Type:** TCP pool, 5 members `172.16.20.124–.128:8200`.
- **Protocol:** L4 TCP pass-through. No persistence (every request is independent).
- **Health monitor** (HTTP, per FortiOS health-check config):
  - Request: `GET /v1/sys/health` on `https://<member-ip>:8200`
  - TLS validation: **off** (the ADC just needs the status code; the node certs
    validate against the cluster CA, not the ADC's trust store)
  - Response mapping:

    | HTTP code | Node state | ADC server state |
    |---|---|---|
    | 200 | active + initialized + unsealed | **UP** |
    | 501 | healthy standby | **DEGRADED** |
    | 503 | sealed (or standby+sealed) | **DOWN** |
    | timeout / connection refused | node down | **DOWN** |

  - Interval 5s, response timeout 3s, retry 2.
  - **Serve DEGRADED members only when no UP member exists.** Normal operation:
    all traffic goes straight to the leader (the single 200); standbys are hot
    spares at the LB level.

## Behaviour during leader election (read this before you page someone)

When the leader dies: (a) the new leader is elected within seconds, (b) until it
passes a 200 health check, the pool shows all-DEGRADED, (c) a client that lands on
a standby during that window cannot forward (no active node advertised yet) and
falls back to a **307 redirect to the leader's `api_addr` — the leader's own
FQDN** (per-node `api_addr`, see above). So you can see a brief redirect churn
(client → standby → 307 to the leader FQDN) lasting up to one health-check
interval. This is expected, self-clearing, and bounded by the 5s interval.
Prerequisite: the client's VLAN can resolve and reach the node FQDNs (firewall
matrix). Mitigations if it ever matters: keep the health interval short, and make
sure application clients **retry** (all of ours should).

Note: the escape hatch documented in the OpenBao HA docs (per-node `api_addr` +
app-VLAN → node-8200 in the firewall) is **the standing configuration here** —
that is exactly the per-node `api_addr` design in the previous section.

## Firewall matrix

| Source | Destination | Ports | Purpose |
|---|---|---|---|
| app VLANs | VIP `openbao.richardson.ca` | 8200/tcp | users + applications (the primary door) |
| app VLANs | each node FQDN | 8200/tcp | 307 redirect fallback (per-node `api_addr`) — keep open; 8201 stays denied |
| admin VLAN | VIP | 8200/tcp | UI + CLI via front door |
| admin VLAN → node hosts | each node | 8200/8201/tcp | operator work (raft ops, per-node status) — optional, tighten if desired |
| node ↔ node (all 5, all-pairs) | each node | 8200/8201/tcp | Raft transport + API + join. Note: 8200 all-pairs is load-bearing — the retry-join bootstrap challenge runs over it; with 8200 blocked, a follower stays sealed even though the seal (8210) is reachable |
| node → seal (4 nodes → node1 host) | node1 host | 8210/tcp | transit auto-unseal |
| FortiADC health-check source | each node | 8200/tcp | pool health checks |
| CheckMK probe vApp (app VLAN) | VIP | 8200/tcp | end-to-end synthetic |

After the VIP is live and verified, tighten app-VLAN access to the nodes to
**8200 only (no 8201)** — 8200 must stay open because the 307 redirect
fallback targets the node FQDNs (per-node `api_addr`). If you ever point
`api_addr` back at the VIP (config change on all five nodes + rolling restart),
you can close app-VLAN → node 8200 again and return to the single-latch policy.

## Maintenance & drain

Taking a node out for upgrade/reboot:

1. FortiADC: disable the pool member (drain) for that node.
2. Wait ≥ one health-check interval for in-flight sessions to drain.
3. Proceed on the node (the cluster runs on the remaining 4 — quorum 3/5).
4. Re-enable the member; confirm it shows DEGRADED (standby) or UP.

Never drain 2+ members at once (below quorum). The rolling-upgrade procedure in
`README.md` follows this.

## Failure modes of the front door itself

- **FortiADC pair**: HA pair — one appliance fails over; both failing = total
  front-door outage *even with a healthy cluster*. Bad config push can take both
  at once. This is a standing risk (see `RISK_ASSESSMENT.md`, R2) with an annual
  maintenance-window drill.
- **DNS**: `openbao.richardson.ca` resolution is a prerequisite for every client;
  keep TTLs short and the zone redundant.
- **Verification after any change**: run the end-to-end probe
  (`monitoring/checkmk/check_openbao_e2e_probe.sh`) from an app-VLAN vApp and
  confirm a real secret read — not just a 200.

## Deployment checklist

- [ ] VIP + pool + health monitor created per spec above
- [ ] All 5 members show UP (leader) / DEGRADED (standbys)
- [ ] End-to-end probe from app VLAN passes (secret read OK)
- [ ] `X-Vault-No-Request-Forwarding` not set by any known client
- [ ] App-VLAN → node 8200 open (307 fallback), app-VLAN → node 8201 denied
- [ ] FortiADC config committed to the config-management system (both appliances synced)
- [ ] Drill: failover with the pair in a maintenance window (annual, see playbooks)
