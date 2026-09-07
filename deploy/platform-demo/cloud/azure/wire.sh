#!/bin/sh
# Name the third cloud in the contracts and the authoring pages: an ADLS
# mirror beside the GCS one and the Polaris catalog beside BigLake, on every
# ingestion. Idempotent; needs the Azure secret (the account name and the
# catalog address are what it writes; no credential leaves Vault).
#
#   . vault/env.sh cloud/azure && cloud/azure/wire.sh
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
: "${SNOOK_ADLS_ACCOUNT:?}"; CONTAINER="${SNOOK_ADLS_CONTAINER:-lake}"
URI="${POLARIS_URI:-http://snook-demo-polaris.eastus.cloudapp.azure.com:8181/api/catalog}"
ACCOUNT="$SNOOK_ADLS_ACCOUNT" CONTAINER="$CONTAINER" URI="$URI" python3 - "$D" <<'PY'
import os, sys, re, json, glob
D=sys.argv[1]; acct=os.environ["ACCOUNT"]; cont=os.environ["CONTAINER"]; uri=os.environ["URI"]
def mirror(table): return "abfss://%s@%s.dfs.core.windows.net/landed/%s" % (cont, acct, table)
also = lambda table: {"name": "azure-polaris", "catalog": {"provider": "polaris", "uri": uri,
                      "props_ref": "vault:secret/data/snook/cloud/azure#CATALOG_PROPS"}, "mirror": mirror(table)}
for p in sorted(glob.glob(os.path.join(D, "contracts", "*.yaml"))):
    s=open(p).read()
    if "azure-polaris" in s: print("kept", os.path.relpath(p, D)); continue
    m=re.search(r"(?m)^  mirrors:\n  - gs://[^/]+/landed/([a-z_]+)\n", s); assert m, p
    table=m.group(1)
    s=s.replace(m.group(0), m.group(0)+"  - %s\n" % mirror(table), 1)
    block=("  - name: azure-polaris\n    catalog:\n      provider: polaris\n      uri: %s\n      props_ref: vault:secret/data/snook/cloud/azure#CATALOG_PROPS\n    mirror: %s\n" % (uri, mirror(table)))
    i=s.index("    mirror: gs://", s.index("  catalogs_also:")); j=s.index("\n", i)+1
    s=s[:j]+block+s[j:]; open(p,"w").write(s); print("wired", os.path.relpath(p, D), table)
# The catalog the authoring pages name: registered through the API when it
# is up, written into its state file when it is not.
import urllib.request, urllib.error
entry={"name":"azure-polaris","provider":"polaris","uri":uri,"props_ref":"vault:secret/data/snook/cloud/azure#CATALOG_PROPS",
       "landed_prefix":"abfss://%s@%s.dfs.core.windows.net/landed" % (cont, acct),"environment":"dev"}
try:
    r=urllib.request.Request("http://127.0.0.1:8081/v1/catalogs",method="POST",data=json.dumps(entry).encode(),headers={"Content-Type":"application/json"})
    with urllib.request.urlopen(r,timeout=10) as x: print("ui catalog azure-polaris: registered through the API")
except Exception as e:
    f=os.path.join(D,".state","snook-api","catalogs.json")
    try: doc=json.load(open(f))
    except Exception: doc={"catalogs":[]}
    items=doc["catalogs"] if isinstance(doc,dict) else doc
    items=[c for c in items if c.get("name")!="azure-polaris"]+[entry]
    if isinstance(doc,dict): doc["catalogs"]=sorted(items,key=lambda c:c["name"])
    else: doc=sorted(items,key=lambda c:c["name"])
    os.makedirs(os.path.dirname(f),exist_ok=True); json.dump(doc,open(f,"w"),indent=2)
    print("ui catalog azure-polaris: written to the API's state (API not up: %s)" % type(e).__name__)
for p in sorted(glob.glob(os.path.join(D, "ui", "*.json"))):
    d=json.load(open(p)); s=json.dumps(d)
    if "gcp-biglake" not in s: continue
    if "azure-polaris" in s: print("kept", os.path.relpath(p, D)); continue
    def walk(o):
        if isinstance(o, dict):
            if "mirrors" in o and isinstance(o["mirrors"], list) and any(str(x).startswith("gs://") for x in o["mirrors"]):
                table=[x for x in o["mirrors"] if str(x).startswith("gs://")][0].rsplit("/",1)[1]
                if not any(str(x).startswith("abfss://") for x in o["mirrors"]): o["mirrors"].append(mirror(table))
            if "catalogs_also" in o and isinstance(o["catalogs_also"], list):
                table=o["catalogs_also"][0]["mirror"].rsplit("/",1)[1]
                if not any(x.get("catalog")=="azure-polaris" for x in o["catalogs_also"]): o["catalogs_also"].append({"catalog": "azure-polaris", "mirror": mirror(table)})
            for v in o.values(): walk(v)
        elif isinstance(o, list):
            for v in o: walk(v)
    walk(d); json.dump(d, open(p,"w"), indent=2); open(p,"a").write("\n"); print("wired", os.path.relpath(p, D))
PY
