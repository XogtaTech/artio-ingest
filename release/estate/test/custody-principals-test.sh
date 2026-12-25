#!/bin/sh
# Artio Custody's vaultsvc principals, as roles/custody/setup.sh installs them
# (custody_vault_principals in lib.sh): the gateway holds exactly what a
# reveal needs, vault:reveal-state among it (without it vaultsvc refuses the
# grant counters and every reveal answers 503 "state"), and the tokenize
# service holds vault:store alone.
#
#   release/estate/test/custody-principals-test.sh
#
# Needs sh, grep and python3.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ESTATE=$HERE/..
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory ($ESTATE); CI lints without -x
. "$ESTATE/lib.sh"

fails=0
# shellcheck disable=SC2016 # the line setup.sh must carry, variables and all, matched as text
if grep -F 'custody_vault_principals "$TOKENIZE_STORE_CRED" "$GATEWAY_VAULT_CRED" "$REVEAL_FETCH_MAX" | put_file "$CONF/vault-principals.json"' \
	"$ESTATE/roles/custody/setup.sh" >/dev/null; then
	echo "ok   roles/custody/setup.sh writes vault-principals.json with custody_vault_principals"
else
	echo "FAIL roles/custody/setup.sh does not write vault-principals.json with custody_vault_principals"
	fails=$((fails + 1))
fi

custody_vault_principals tok-cred gw-cred 4096 | python3 -I -c '
import json, sys
p = json.load(sys.stdin)
want = {
    "tok-cred": ("tokenize-service", {"vault:store"}, 1000000),
    "gw-cred": ("gateway", {"vault:fetch", "vault:attributes", "vault:attributes:bin", "vault:reveal-state"}, 4096),
}
bad = 0
if set(p) != set(want):
    print("FAIL principals %s, want %s" % (sorted(p), sorted(want)))
    bad = 1
for cred, (name, caps, rows) in want.items():
    got = p.get(cred, {})
    if (got.get("Name") != name or set(got.get("Capabilities", [])) != caps
            or got.get("MaxRows") != rows or got.get("CDEAttested") is not True):
        print("FAIL %s: %s, want %s MaxRows %d" % (name, got, sorted(caps), rows))
        bad = 1
    else:
        print("ok   %s: %s" % (name, " ".join(sorted(caps))))
sys.exit(bad)
' || fails=$((fails + 1))
exit "$fails"
