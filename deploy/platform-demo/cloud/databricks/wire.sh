#!/bin/sh
# Make Unity Catalog on Databricks the third lake every ingestion lands in, in
# place of Polaris: bank-lake-azure in catalogs/clouds.json (a managed table's
# files are Unity's to place, so it lands @table), and the ETL pod's catalogs
# file. No contract or pipeline changes: they name bank-lake. Idempotent;
# needs the Databricks secret (only the host and the catalog name are
# written; no credential leaves Vault).
#
#   . vault/env.sh cloud/azure && . vault/env.sh cloud/databricks && cloud/databricks/wire.sh
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
: "${DATABRICKS_HOST:?}" "${CATALOG_URI:?}" "${OAUTH_URI:?}"
CATALOG="${DATABRICKS_CATALOG:-artio_demo}"
URI="$CATALOG_URI" CATALOG="$CATALOG" python3 - "$D" <<'PY'
import json, os, sys
D = sys.argv[1]
def unity(credref, landing=None):
    e = {"kind": "unity", "warehouse": os.environ["CATALOG"], "access": "readwrite",
         "properties": {"uri": os.environ["URI"], "scope": os.environ.get("CATALOG_SCOPE", ""),
                        "rest.authorization-url": os.environ["OAUTH_URI"]},
         "propertiesRef": {"credential": credref}}
    if landing:
        e["landing"] = landing
    return e
def write(path, doc):
    json.dump(doc, open(path, "w"), indent=2); open(path, "a").write("\n"); print("wrote", os.path.relpath(path, D))
# The ingestions' third lake.
path = os.path.join(D, "catalogs", "clouds.json")
cats = json.load(open(path))
cats["bank-lake-azure"] = unity("vault:secret/data/artio/cloud/databricks#CATALOG_CREDENTIAL", landing="@table")
also = cats["bank-lake"].setdefault("also", [])
if "bank-lake-azure" not in also:
    also.append("bank-lake-azure")
write(path, cats)
# The ETL's lake when it runs on Databricks' side: from this machine, and in the pod.
write(os.path.join(D, "etl", "catalogs.databricks.json"), {"bank-lake": unity("vault:secret/data/artio/cloud/databricks#CATALOG_CREDENTIAL")})
write(os.path.join(D, "etl", "catalogs.dbx.json"), {"bank-lake": unity("env:CATALOG_CREDENTIAL")})
json.dump({"connections": {}}, open(os.path.join(D, "etl", "connections.dbx.json"), "w"), indent=2)
PY
