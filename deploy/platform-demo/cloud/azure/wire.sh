#!/bin/sh
# Make Polaris on Azure the third lake every ingestion lands in: one entry in
# catalogs/clouds.json, bank-lake-azure, with the ADLS landing under it, and
# bank-lake told to commit there too. No contract or pipeline changes: they
# name bank-lake, and which lakes that is is the catalogs file's to say.
# Idempotent; needs the Azure secret (the account name and the catalog
# address are what it writes; no credential leaves Vault).
#
#   . vault/env.sh cloud/azure && cloud/azure/wire.sh
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
: "${ARTIO_ADLS_ACCOUNT:?}"; CONTAINER="${ARTIO_ADLS_CONTAINER:-lake}"
URI="${POLARIS_URI:-http://artio-demo-polaris.eastus.cloudapp.azure.com:8181/api/catalog}"
ACCOUNT="$ARTIO_ADLS_ACCOUNT" CONTAINER="$CONTAINER" URI="$URI" python3 - "$D/catalogs/clouds.json" <<'PY'
import json, os, sys
path = sys.argv[1]
cats = json.load(open(path))
cats["bank-lake-azure"] = {
    "kind": "polaris",
    "warehouse": "artio_demo",
    "landing": "abfss://%s@%s.dfs.core.windows.net/landed" % (os.environ["CONTAINER"], os.environ["ACCOUNT"]),
    "access": "readwrite",
    "properties": {"uri": os.environ["URI"], "scope": "PRINCIPAL_ROLE:ALL",
                   "oauth2-server-uri": os.environ["URI"] + "/v1/oauth/tokens"},
    "propertiesRef": {"credential": "vault:secret/data/artio/cloud/azure#POLARIS_CREDENTIAL"},
}
also = cats["bank-lake"].setdefault("also", [])
if "bank-lake-azure" not in also:
    also.append("bank-lake-azure")
json.dump(cats, open(path, "w"), indent=2); open(path, "a").write("\n")
print("catalogs/clouds.json: bank-lake-azure is Polaris; bank-lake also commits there")
PY
