# Seal node — Shamir-sealed by hand on boot: the one manual step in this design.
# It holds the transit key that auto-unseals the 5-node cluster.
# Losing its data dir = losing the wrapping key (see README: backups + recovery).
ui = true
disable_mlock = true

listener "tcp" {
  address         = "0.0.0.0:8200"
  tls_cert_file   = "/openbao/config/bao-seal.crt"
  tls_key_file    = "/openbao/config/bao-seal.key"
  tls_min_version = "tls12"
}

api_addr     = "https://ca-wpg-openbao-01.richardson.ca:8210"
cluster_addr = "https://ca-wpg-openbao-01.richardson.ca:8211"

# Standalone single-node Raft cluster — no retry_join.
# Shamir seal is the implicit default (no seal stanza needed).
storage "raft" {
  path    = "/openbao/file"
  node_id = "bao-seal"
}
