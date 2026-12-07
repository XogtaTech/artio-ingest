#!/bin/sh
# The estate's Vault: HashiCorp Vault in Docker with file storage, so what
# is stored survives a restart; initialised once, unsealed on every start.
# The unseal key and the root token live in .state/vault (mode 600) and are
# never printed. One policy reads secret/artio/*; one AppRole per tool.
#
#   vault/up.sh            # start (initialise the first time), unseal, ensure roles
#   vault/put.sh <path>    # write a secret, prompted, echoing nothing
#   vault/down.sh          # stop; the data stays
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
ST="$D/.state/vault"; PORT="${VAULT_PORT:-18300}"
mkdir -p "$ST/data"; chmod 700 "$ST"
umask 077
cat > "$ST/config.hcl" <<CFG
ui = false
disable_mlock = true
listener "tcp" { address = "0.0.0.0:8200"  tls_disable = 1 }
storage "file" { path = "/vault/file" }
CFG
# The image runs as user vault, which must read this; it holds no secret.
# (Colima's file sharing hides the owner; Docker on Linux does not.)
chmod 644 "$ST/config.hcl"
if ! docker ps --format '{{.Names}}' | grep -q '^artio-vault$'; then
  docker rm -f artio-vault >/dev/null 2>&1 || true
  # The image runs as user vault; the bind-mounted store must be writable by
  # it, and the directory is private to this machine's user regardless.
  chmod 777 "$ST/data"
  docker run -d --name artio-vault -p "127.0.0.1:$PORT:8200" --cap-add IPC_LOCK \
    -v "$ST/data:/vault/file" -v "$ST/config.hcl:/vault/config/config.hcl:ro" \
    hashicorp/vault:latest server >/dev/null
fi
for _ in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$PORT/v1/sys/init" 2>/dev/null && break; sleep 1; done
docker ps --format '{{.Names}}' | grep -q '^artio-vault$' || { echo "vault did not start:" >&2; docker logs artio-vault 2>&1 | tail -3 >&2; exit 1; }
V() { docker exec -i -e VAULT_ADDR=http://127.0.0.1:8200 ${VAULT_TOKEN:+-e VAULT_TOKEN=$VAULT_TOKEN} artio-vault vault "$@"; }
if [ "$(curl -s "http://127.0.0.1:$PORT/v1/sys/init" | grep -o '"initialized":[a-z]*')" = '"initialized":false' ]; then
  V operator init -key-shares=1 -key-threshold=1 -format=json > "$ST/init.json"
  python3 - "$ST" <<'PY'
import json,sys,os
st=sys.argv[1]; d=json.load(open(st+'/init.json'))
open(st+'/unseal.key','w').write(d['unseal_keys_b64'][0]); open(st+'/root.env','w').write('VAULT_ROOT_TOKEN=%s\n'%d['root_token'])
os.remove(st+'/init.json')
PY
fi
if [ "$(curl -s "http://127.0.0.1:$PORT/v1/sys/seal-status" | grep -o '"sealed":[a-z]*')" = '"sealed":true' ]; then
  V operator unseal "$(cat "$ST/unseal.key")" >/dev/null
fi
. "$ST/root.env"; export VAULT_TOKEN="$VAULT_ROOT_TOKEN"
V secrets list -format=json | grep -q '"secret/"' || V secrets enable -path=secret kv-v2 >/dev/null
V auth list -format=json | grep -q '"approle/"' || V auth enable approle >/dev/null
V policy write artio-demo - < "$D/vault/policy.hcl" >/dev/null
for role in artio-run artio-ship artio-etl; do
  V write "auth/approle/role/$role" token_policies=artio-demo token_ttl=2h secret_id_num_uses=0 >/dev/null
  RID=$(V read -field=role_id "auth/approle/role/$role/role-id")
  SID=$(V write -f -field=secret_id "auth/approle/role/$role/secret-id")
  printf 'VAULT_ADDR=http://127.0.0.1:%s\nVAULT_ROLE_ID=%s\nVAULT_SECRET_ID=%s\n' "$PORT" "$RID" "$SID" > "$ST/approle-$role.env"
done
echo "vault on http://127.0.0.1:$PORT — unsealed; policy artio-demo; AppRoles artio-run, artio-ship, artio-etl in $ST (mode 600)"
