# OpenBao token policy: netbox-ca-wpg-ipam
#
# Least privilege for the Netbox deployment play on ca-wpg-ipam.
# Grants read-only access to the KV v2 secret holding the Cloudflare API
# token that Traefik uses for Let's Encrypt DNS-01 challenges.

path "kv/data/infrastructure/ca-wpg-ipam/cloudflare" {
  capabilities = ["read"]
}
