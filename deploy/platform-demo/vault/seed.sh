#!/bin/sh
# Move the demo's existing secrets into Vault from where they live today —
# the oracle loader's DSN file, env.sh, the Artio Keyring capability file — so the
# contracts and the pipelines can point at references. Dev values; the cloud
# credentials are never seeded from a file, only through put.sh.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); ST="$D/.state/vault"
. "$ST/root.env"
V() { docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$VAULT_ROOT_TOKEN" artio-vault vault "$@" >/dev/null; }
. "$D/env.sh" >/dev/null 2>&1 || true
. "$D/secret-files.sh"
# env.sh leaves each secret as a file (NAME_FILE); artio_secret reads either form.
KYC_DSN=$(artio_secret KYC_DSN); BRANCH_DSN=$(artio_secret BRANCH_DSN); CATALOG_PROPS=$(artio_secret CATALOG_PROPS)
[ -n "${KYC_DSN:-}" ] && V kv put -mount=secret artio/kyc dsn="$KYC_DSN" && echo "secret/artio/kyc: dsn"
[ -n "${BRANCH_DSN:-}" ] && V kv put -mount=secret artio/branch dsn="$BRANCH_DSN" && echo "secret/artio/branch: dsn"
[ -n "${CATALOG_PROPS:-}" ] && V kv put -mount=secret artio/lake props="$CATALOG_PROPS" && echo "secret/artio/lake: props"
if [ -f "$D/.state/keyring.env" ]; then
  cap=$(sed -n 's/^ARTIO_KEYRING_RESTRICTED_CAPABILITY=//p' "$D/.state/keyring.env" | head -1)
  [ -n "$cap" ] && V kv put -mount=secret artio/keyring restricted_capability="$cap" && echo "secret/artio/keyring: restricted_capability"
fi
V kv put -mount=secret artio/channels brokers="127.0.0.1:$ARTIO_KAFKA_PORT" && echo "secret/artio/channels: brokers"
