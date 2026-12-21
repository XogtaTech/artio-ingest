#!/bin/sh
# A local HashiCorp Vault for exercising vault: references end to end.
#
# Dev mode, in Docker, with an AppRole that can read secret/artio/* and
# nothing else, and a two-version secret at secret/artio/claims-db whose
# current dsn carries a password the database does not yet have — which is
# the rotation-in-progress case the resolver exists for. The root token and
# the AppRole ids land in .state/, mode 600, and are never printed.
#
#   ./deploy/vault/up.sh          stand it up
#   ./deploy/vault/verify.sh      resolve through it from Go, then run a contract
#   ./deploy/vault/down.sh        tear it down
set -eu
cd "$(dirname "$0")"
PORT="${VAULT_PORT:-18300}"
STATE=.state; mkdir -p $STATE; chmod 700 $STATE
umask 077
ROOT=$(openssl rand -hex 16)
printf 'VAULT_ROOT_TOKEN=%s\n' "$ROOT" > $STATE/root.env
docker rm -f artio-vault >/dev/null 2>&1 || true
docker run -d --name artio-vault -p "$PORT:8200" --cap-add IPC_LOCK \
  -e VAULT_DEV_ROOT_TOKEN_ID="$ROOT" -e VAULT_DEV_LISTEN_ADDRESS=0.0.0.0:8200 \
  hashicorp/vault:latest >/dev/null
for _ in $(seq 1 30); do curl -sf "http://127.0.0.1:$PORT/v1/sys/health" >/dev/null 2>&1 && break; sleep 1; done
v() { docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$ROOT" artio-vault vault "$@" >/dev/null; }
v auth enable approle
printf 'path "secret/data/artio/*" { capabilities = ["read"] }\npath "secret/metadata/artio/*" { capabilities = ["read","list"] }\n' \
  | v policy write artio-reader -
v write auth/approle/role/artio-run token_policies=artio-reader token_ttl=1h secret_id_num_uses=0
RID=$(docker exec -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$ROOT" artio-vault vault read -field=role_id auth/approle/role/artio-run/role-id)
SID=$(docker exec -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$ROOT" artio-vault vault write -f -field=secret_id auth/approle/role/artio-run/secret-id)
# The secret_id is a secret, so it is a file of its own and approle.env names
# it as VAULT_SECRET_ID_FILE: artio-run refuses VAULT_SECRET_ID in the
# environment unless told -allow-env-secrets.
printf '%s\n' "$SID" > $STATE/secret-id
printf 'ARTIO_ALLOW_LOOPBACK_HTTP=1\nVAULT_ADDR=http://127.0.0.1:%s\nVAULT_ROLE_ID=%s\nVAULT_SECRET_ID_FILE=%s\n' "$PORT" "$RID" "$(pwd)/$STATE/secret-id" > $STATE/approle.env
DB="${CLAIMS_DB:-127.0.0.1:5455/keyring?sslmode=disable}"
v kv put -mount=secret artio/claims-db dsn="postgres://app:pw-v1@$DB" host=127.0.0.1
v kv put -mount=secret artio/claims-db dsn="postgres://app:pw-v2@$DB" host=127.0.0.1
echo "vault on http://127.0.0.1:$PORT — AppRole ids in $STATE/approle.env; secret/artio/claims-db has versions 1 (pw-v1) and 2 (pw-v2)"
echo "Next: ./deploy/vault/verify.sh   (needs a Postgres at $DB whose role 'app' still has pw-v1)"
