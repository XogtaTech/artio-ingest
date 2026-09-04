#!/bin/sh
# Move the demo's existing secrets into Vault from where they live today —
# the oracle loader's DSN file, env.sh, the Keyring capability file — so the
# contracts and the pipelines can point at references. Dev values; the cloud
# credentials are never seeded from a file, only through put.sh.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); ST="$D/.state/vault"
. "$ST/root.env"
V() { docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$VAULT_ROOT_TOKEN" snook-vault vault "$@" >/dev/null; }
. "$D/env.sh" >/dev/null 2>&1 || true
[ -n "${KYC_DSN:-}" ] && V kv put -mount=secret snook/kyc dsn="$KYC_DSN" && echo "secret/snook/kyc: dsn"
[ -n "${BRANCH_DSN:-}" ] && V kv put -mount=secret snook/branch dsn="$BRANCH_DSN" && echo "secret/snook/branch: dsn"
[ -n "${CATALOG_PROPS:-}" ] && V kv put -mount=secret snook/lake props="$CATALOG_PROPS" && echo "secret/snook/lake: props"
if [ -f "$D/.state/keyring.env" ]; then
  cap=$(sed -n 's/^KEYRING_RESTRICTED_CAPABILITY=//p' "$D/.state/keyring.env" | head -1)
  [ -n "$cap" ] && V kv put -mount=secret snook/keyring restricted_capability="$cap" && echo "secret/snook/keyring: restricted_capability"
fi
V kv put -mount=secret snook/channels brokers="127.0.0.1:9094" && echo "secret/snook/channels: brokers"
