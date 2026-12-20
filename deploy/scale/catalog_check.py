"""Did the classification reach the catalog, on every table that ran?

This is the end of the chain the last few days built: a column is classified in
the UI, the decision is recorded in the contract, and artio-load publishes it as
table properties the moment the rows land. If it holds across 180 pipelines it
holds.
"""

from __future__ import annotations

import collections
import json
import urllib.request

CATALOG = "http://localhost:8181"
PREFIX = "artio.classification."


def get(path: str):
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- CATALOG is the constant http://localhost:8181 (local REST catalog); emr-namespace routes, table names from its own listing
    with urllib.request.urlopen(CATALOG + path, timeout=30) as r:  # nosec B310 -- CATALOG is the constant http://localhost:8181 (local REST catalog); emr-namespace routes, table names from its own listing
        return json.load(r)


def main():
    try:
        listing = get("/v1/namespaces/emr/tables")
    except Exception as exc:  # noqa: BLE001
        print(f"catalog unreachable: {exc}")
        return

    idents = [i["name"] for i in listing.get("identifiers", [])]
    print(f"tables in emr namespace: {len(idents)}")

    classified, unclassified = [], []
    total_cols = 0
    unprotected = collections.Counter()
    by_class = collections.Counter()

    for name in sorted(idents):
        try:
            doc = get(f"/v1/namespaces/emr/tables/{name}")
        except Exception:  # noqa: BLE001
            continue
        props = (doc.get("metadata") or {}).get("properties") or {}
        cols = {k[len(PREFIX) + len("column."):]: v
                for k, v in props.items() if k.startswith(PREFIX + "column.")}
        if not cols:
            unclassified.append(name)
            continue
        classified.append(name)
        total_cols += len(cols)
        for value in cols.values():
            if value == "declassified":
                continue
            cls, _, mode = value.partition(":")
            by_class[cls] += 1
            if mode == "none":
                unprotected[cls] += 1

    print(f"tables carrying classification: {len(classified)}")
    print(f"tables without: {len(unclassified)}")
    print(f"classified columns published: {total_cols}")
    print(f"by class: {dict(by_class)}")
    print(f"carried in the clear: {dict(unprotected)}")
    if unclassified[:5]:
        print(f"first few without: {unclassified[:5]}")


if __name__ == "__main__":
    main()
