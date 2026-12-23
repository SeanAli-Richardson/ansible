# OpenBao node ca-wpg-openbao-05.richardson.ca — integrated storage (Raft), transit auto-unseal.
# All five node configs are identical except node_id and the retry_join block.

ui = true
disable_mlock = true

listener "tcp" {
  address         = "0.0.0.0:8200"
  tls_cert_file   = "/openbao/config/bao-05.crt"
  tls_key_file    = "/openbao/config/bao-05.key"
  tls_min_version = "tls12"
}

api_addr     = "https://ca-wpg-openbao-05.richardson.ca:8200"
# 307-redirect fallback targets the LEADER's api_addr (its own FQDN), not the
# VIP — clients must reach node FQDNs on 8200 (fortiadc.md, firewall matrix)
cluster_addr = "https://ca-wpg-openbao-05.richardson.ca:8201"

storage "raft" {
  path    = "/openbao/file"
  node_id = "bao-05"

  # Join hints — any surviving leader will answer. All five listed so the node
  # can re-join via whichever peers are up when it comes back from failure.
  retry_join {
    leader_api_addr       = "https://ca-wpg-openbao-01.richardson.ca:8200"
    leader_ca_cert_file   = "/openbao/config/ca.crt"
    leader_tls_servername = "ca-wpg-openbao-01.richardson.ca"
  }

  retry_join {
    leader_api_addr       = "https://ca-wpg-openbao-02.richardson.ca:8200"
    leader_ca_cert_file   = "/openbao/config/ca.crt"
    leader_tls_servername = "ca-wpg-openbao-02.richardson.ca"
  }

  retry_join {
    leader_api_addr       = "https://ca-wpg-openbao-03.richardson.ca:8200"
    leader_ca_cert_file   = "/openbao/config/ca.crt"
    leader_tls_servername = "ca-wpg-openbao-03.richardson.ca"
  }

  retry_join {
    leader_api_addr       = "https://ca-wpg-openbao-04.richardson.ca:8200"
    leader_ca_cert_file   = "/openbao/config/ca.crt"
    leader_tls_servername = "ca-wpg-openbao-04.richardson.ca"
  }

  retry_join {
    leader_api_addr       = "https://ca-wpg-openbao-05.richardson.ca:8200"
    leader_ca_cert_file   = "/openbao/config/ca.crt"
    leader_tls_servername = "ca-wpg-openbao-05.richardson.ca"
  }
}

# Transit auto-unseal: this node's root key is wrapped by the transit key on
# the seal node, so every container restart unseals itself — no key ceremony.
# The BAO_TOKEN for the seal comes from ./secrets/seal.env (env_file),
# deliberately not in this file.
seal "transit" {
  address         = "https://ca-wpg-openbao-01.richardson.ca:8210"
  key_name        = "autounseal"
  mount_path      = "transit/"
  tls_ca_cert     = "/openbao/config/ca.crt"
  disable_renewal = false
}
