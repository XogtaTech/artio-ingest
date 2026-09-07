#!/bin/sh
# Name Unity Catalog in the contracts, the authoring pages and the ETL:
# the catalogs files for this machine and for the pod, the pipelines
# re-pointed, and a third catalog on every ingestion in place of Polaris.
# Idempotent; needs the Databricks secret (only the host and the catalog
# name are written; no credential leaves Vault).
#
#   . vault/env.sh cloud/azure && . vault/env.sh cloud/databricks && cloud/databricks/wire.sh
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
: "${DATABRICKS_HOST:?}" "${CATALOG_URI:?}"
CATALOG="${DATABRICKS_CATALOG:-snook_demo}"
URI="$CATALOG_URI" CATALOG="$CATALOG" python3 - "$D" <<'PY'
import os, sys, re, json, glob
D=sys.argv[1]; uri=os.environ["URI"]; cat=os.environ["CATALOG"]
# A managed table's files live where Unity puts them; the contract says so
# rather than naming a prefix of its own.
PREFIX='"@table"'

def catalogs(credref):
    return {"azure-unity": {"kind": "unity", "warehouse": cat, "access": "readwrite",
            "properties": {"uri": uri, "scope": os.environ.get("CATALOG_SCOPE", ""),
                           "rest.authorization-url": os.environ.get("OAUTH_URI", "")},
            "propertiesRef": {"credential": credref}}}

# The credential is a pair Vault holds as two fields of the azure secret;
# vault/env.sh joins them, so both files name that environment.
for path, ref in (("etl/catalogs.databricks.json", "vault:secret/data/snook/cloud/databricks#CATALOG_CREDENTIAL"),
                  ("etl/catalogs.dbx.json", "env:CATALOG_CREDENTIAL")):
    p=os.path.join(D, path)
    doc=catalogs(ref); doc["azure-unity"]["properties"]["rest.authorization-url"]=os.environ["OAUTH_URI"]
    json.dump(doc, open(p,"w"), indent=2); open(p,"a").write("\n"); print("wrote", path)

# The pod's pipelines: the same files with the catalog's name changed.
os.makedirs(os.path.join(D,"etl","dbx"), exist_ok=True)
for src in sorted(glob.glob(os.path.join(D,"etl","aks","*.pipeline.json"))):
    s=open(src).read().replace("azure-polaris","azure-unity")
    open(os.path.join(D,"etl","dbx",os.path.basename(src)),"w").write(s)
print("wrote etl/dbx/*.pipeline.json")
json.dump({"connections": {}}, open(os.path.join(D,"etl","connections.dbx.json"),"w"), indent=2)

# The contracts: Unity beside Glue and BigLake, in place of Polaris.
also = ("  - name: azure-unity\n    catalog:\n      provider: unity\n      uri: %s\n"
        "      props_ref: vault:secret/data/snook/cloud/databricks#CATALOG_PROPS\n"
        "    mirror: %s\n")
for p in sorted(glob.glob(os.path.join(D, "contracts", "*.yaml"))):
    s=open(p).read()
    if "azure-unity" in s: print("kept", os.path.relpath(p, D)); continue
    m=re.search(r"(?m)^  - name: azure-polaris\n(?:    .*\n|      .*\n)+", s)
    if not m: print("no polaris entry in", os.path.relpath(p, D)); continue
    s=s[:m.start()]+(also % (uri, PREFIX))+s[m.end():]
    # The ADLS mirror of the Polaris days is no longer a mirror: a managed
    # table's files are Unity's to place, so the entry names the table.
    s=re.sub(r"(?m)^  - abfss://[^\n]*\n", "", s)
    open(p,"w").write(s); print("wired", os.path.relpath(p, D))
PY
