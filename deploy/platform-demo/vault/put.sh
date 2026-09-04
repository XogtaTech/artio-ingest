#!/bin/sh
# Write one secret's keys to secret/snook/<path>, prompted and never echoed.
#
#   vault/put.sh cloud/aws AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION SNOOK_CLOUD_BUCKET SNOOK_GLUE_DATABASE
#   vault/put.sh kyc dsn
#
# Nothing typed here reaches the shell history, a file in the repo or a chat:
# the values go from the terminal to Vault and nowhere else.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); ST="$D/.state/vault"
[ $# -ge 2 ] || { echo "usage: vault/put.sh <path under secret/snook/> <key> [<key>...]" >&2; exit 2; }
p="$1"; shift
. "$ST/root.env"
args=""
for k in "$@"; do
  printf '%s: ' "$k" >&2; stty -echo; read -r v; stty echo; printf '\n' >&2
  args="$args $k=$v"
done
# shellcheck disable=SC2086
docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 -e VAULT_TOKEN="$VAULT_ROOT_TOKEN" snook-vault vault kv put -mount=secret "snook/$p" $args >/dev/null
echo "secret/snook/$p written: $*"
