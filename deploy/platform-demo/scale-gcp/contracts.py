#!/usr/bin/env python3
"""The scale runs' contracts, derived from the demo's own.

The demo's four contracts land in three clouds at once. The scale runs land
in one, GCS under BigLake, and read the customer profile from Postgres rather
than Oracle Free (whose 12 GB cap the profile outgrows at 50M rows). Deriving
the contracts keeps everything else identical: the protection of every
column, the data-quality rules, the drift policy, the load mode.

    scale-gcp/contracts.py gcp   <bucket>    GCS + BigLake, the runs themselves
    scale-gcp/contracts.py local             the local MinIO lake, to prove the chain first

Writes scale-gcp/contracts/<target>/*.yaml. The profile's schema block is
taken from `artio-run scaffold` against the Postgres table (scale-gcp/
.state/kyc-scaffold.yaml), so its source types are what the extract will
report and the fingerprint check compares like with like.
"""
import copy
import os
import sys

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
DEMO = os.path.dirname(HERE)
STATE = os.path.join(HERE, ".state")
NAMES = ["customer-profile-kyc", "card-txn", "branch-lookup", "customer-events"]


def destination(dest, target, bucket, table_dir):
    for k in ("mirrors", "catalogs_also"):
        dest.pop(k, None)
    if target == "gcp":
        dest["catalog"] = {
            "provider": "biglake",
            "uri": "https://biglake.googleapis.com/iceberg/v1/restcatalog",
            "props_ref": "vault:secret/data/artio/cloud/gcp#CATALOG_PROPS",
        }
        dest["landed_prefix"] = f"gs://{bucket}/landed/{table_dir}"
    else:
        dest["catalog"] = {"provider": "rest", "uri": "http://localhost:8182", "props_ref": "env:CATALOG_PROPS"}
        dest["landed_prefix"] = f"s3://warehouse/landed/{table_dir}"
        # The MinIO lake on this machine: on site, so the classified columns
        # the demo carries in the clear may land in it. gcp states nothing and
        # is held to protected, as any destination that is not a local path is.
        dest["egress"] = "permitted"


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("gcp", "local"):
        sys.exit(__doc__)
    target = sys.argv[1]
    bucket = sys.argv[2] if target == "gcp" else ""
    if target == "gcp" and not bucket:
        sys.exit("gcp needs the bucket")
    out = os.path.join(HERE, "contracts", target)
    os.makedirs(out, exist_ok=True)
    for name in NAMES:
        with open(os.path.join(DEMO, "contracts", name + ".yaml")) as f:
            c = yaml.safe_load(f)
        table_dir = c["destination"]["table"].split(".", 1)[1]
        destination(c["destination"], target, bucket, table_dir)
        if name == "customer-profile-kyc":
            c["description"] = c["description"].replace("core banking Oracle", "core banking Postgres (the scale runs)")
            c["source"] = {"kind": "sql", "engine": "postgres", "dsn_ref": "vault:secret/data/artio/kyc-scale#dsn", "table": "kyc.customer_profile"}
            # Read over several connections, split on the key. The source is
            # what paces this ingestion — Postgres alone takes 24 s to produce
            # 5M of these rows — and eight readers cut 5M from 27 s to 11 s.
            # It needs a partition column the dialect can address, which is why
            # artio-extract now quotes an identifier it would otherwise fold
            # (sqlextract.QuoteIdent); before that this column was unusable.
            c["extract"] = dict(c.get("extract") or {}, parallel=int(os.environ.get("SCALE_READERS", "8")),
                                partition_column="CUSTOMER_ID")
            scaffold = os.path.join(STATE, "kyc-scaffold.yaml")
            with open(scaffold) as f:
                s = yaml.safe_load(f)
            fields = {x["name"]: x for x in s["schema"]["fields"]}
            # The scaffold's types, the demo's order and nullability; a field
            # the source lacks is an error here rather than drift at run time.
            have = [x["name"] for x in c["schema"]["fields"]]
            missing = [n for n in have if n not in fields]
            extra = [n for n in fields if n not in have]
            if missing or extra:
                sys.exit(f"kyc schema differs from the demo contract: missing {missing}, extra {extra}")
            # Only the fields change; what the loader adds (business_date) stays.
            c["schema"]["fields"] = [copy.deepcopy(fields[n]) for n in have]
        if name == "card-txn":
            # The EBCDIC feed decodes record ranges in parallel: 2M records
            # went from 40.9 s to 6.9 s at eight workers, and the 100M run's
            # feed is 20M of them. The capability was always there; the demo's
            # contracts never asked for it.
            c["extract"] = dict(c.get("extract") or {}, decode_workers=int(os.environ.get("SCALE_DECODERS", "8")))
            land = os.path.join(HERE, ".state", "landing")
            c["source"]["data"] = os.path.join(land, "card_txn_*.dat")
            c["source"]["copybook"] = os.path.join(HERE, ".state", "data", "card_txn_v2.cpy")
            c["source"]["archive_to"] = os.path.join(HERE, ".state", "archive")
        with open(os.path.join(out, name + ".yaml"), "w") as f:
            f.write(f"# Derived from contracts/{name}.yaml by scale-gcp/contracts.py {target}; do not edit.\n")
            yaml.safe_dump(c, f, sort_keys=False, width=100)
        print(os.path.join(out, name + ".yaml"))


if __name__ == "__main__":
    main()
