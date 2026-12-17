# Loopback only: nothing off this host talks to Vault, and the services that do
# are on this host by design — the key material must not cross a wire at all.
ui = false
disable_mlock = false
storage "file" { path = "/var/lib/vault" }
listener "tcp" {
  address       = "127.0.0.1:8200"
  tls_cert_file = "/etc/vault.d/tls.crt"
  tls_key_file  = "/etc/vault.d/tls.key"
  tls_min_version = "tls12"
}
api_addr = "https://127.0.0.1:8200"
