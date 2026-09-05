#!/bin/sh
# Source this to export the keys of one Vault secret into the environment
# of the shell — the cloud credentials the extract's mirror sinks and
# snook-ship read from the process environment (AWS_*, GOOGLE_*, AZURE_*).
# Logs in with the snook-run AppRole; prints nothing.
#
#   . vault/env.sh cloud/aws
#
# The contracts and the catalogs never need this: they carry vault:
# references the run resolves itself. This is for the tools that take
# their credentials from the environment and nowhere else.
# The demo directory: env.sh's own D when sourced from there — $0 is then the
# script that sourced env.sh, wherever that lives — else this file's parent.
_D="${D:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}"; [ -n "$_D" ] || _D="$PWD"
. "$_D/.state/vault/approle-snook-run.env"
_TOK=$(curl -s -X POST "$VAULT_ADDR/v1/auth/approle/login" -d "{\"role_id\":\"$VAULT_ROLE_ID\",\"secret_id\":\"$VAULT_SECRET_ID\"}" | python3 -c "import sys,json; print(json.load(sys.stdin)['auth']['client_token'])")
eval "$(curl -s -H "X-Vault-Token: $_TOK" "$VAULT_ADDR/v1/secret/data/snook/$1" | python3 -c "
import sys,json,shlex
d=json.load(sys.stdin).get('data',{}).get('data',{})
for k,v in d.items(): print('export %s=%s' % (k, shlex.quote(v)))")"
unset _TOK _D
