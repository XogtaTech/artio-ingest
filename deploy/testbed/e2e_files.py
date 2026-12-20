#!/usr/bin/env python3
"""End-to-end: five file formats through artio-ingest-api to five validated contracts.

    python3 deploy/testbed/e2e_files.py

Registers a connection per format, reads each schema, classifies each, accepts
the proposals, and renders a contract that `artio-run validate` has to accept.

This is a test harness, so it reports what happened rather than asserting and
dying on the first difference. The point is to find issues, and a run that stops
at the first one finds exactly one.
"""

import argparse
import json
import pathlib
import sys
import urllib.error
import urllib.request

API = "http://localhost:8081"
DATA = pathlib.Path(__file__).parent / "data"

FORMATS = [
    {"name": "csv", "kind": "csv", "path": "customers.csv"},
    {"name": "parquet", "kind": "parquet", "path": "customers.parquet"},
    {"name": "avro", "kind": "avro", "path": "customers.avro"},
    {"name": "ebcdic", "kind": "copybook", "path": "customers.ebcdic",
     "copybook": "customers.cpy", "code_page": "cp037", "encoding": "ebcdic"},
    {"name": "fixed", "kind": "fixed", "path": "customers.fixed",
     "copybook": "customers.cpy", "encoding": "ascii"},
]


def call(method: str, path: str, body=None):
    req = urllib.request.Request(
        API + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Content-Type": "application/json"})
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- API is the constant http://localhost:8081 (local artio-ingest-api); paths are this script's own routes
        with urllib.request.urlopen(req, timeout=600) as r:  # nosec B310 -- API is the constant http://localhost:8081 (local artio-ingest-api); paths are this script's own routes
            return json.loads(r.read() or "{}")
    except urllib.error.HTTPError as e:
        detail = e.read().decode()[:400]
        raise RuntimeError(f"{method} {path} -> {e.code}: {detail}") from None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--regions", default="CA")
    ap.add_argument("--rows", type=int, default=150)
    args = ap.parse_args()
    regions = [r for r in args.regions.split(",") if r]

    results = []
    for fmt in FORMATS:
        name = f"cust-{fmt['name']}"
        row = {"format": fmt["name"], "issues": []}
        try:
            conn = {"name": name, "kind": fmt["kind"], "environment": "dev",
                    "path": str(DATA / fmt["path"])}
            for k in ("copybook", "code_page", "encoding"):
                if k in fmt:
                    conn[k] = str(DATA / fmt[k]) if k == "copybook" else fmt[k]
            call("POST", "/v1/connections", conn)

            disc = call("POST", f"/v1/discoveries?connection={name}&limit={args.rows}")
            row["decoder"] = disc["decoder"]
            row["columns"] = len(disc["columns"])

            cls = call("POST", "/v1/classifications",
                       {"regions": regions, "connection": name, "max_rows": args.rows})
            accepted = [
                {"name": c["column"], "class": c["class"], "mode": c["mode"],
                 **({"tweak_scope": "column"} if c["mode"] == "fpe" else {}),
                 "classified_by": c["basis"]}
                for c in cls["columns"] if c["class"] and c["mode"]
            ]
            row["masked"] = [a["name"] for a in accepted]
            row["disagreements"] = [c["column"] for c in cls["columns"]
                                    if c["agreement"] == "disagree"]

            draft = {
                "name": f"customers-{fmt['name']}", "connection": name,
                "flow": "extract-ingest", "fields": disc["fields"],
                "tokenization_columns": accepted,
                "dest_table": f"raw.customers_{fmt['name']}",
                # Three defects used to live on these three lines, and every
                # draft this generator made carried all of them:
                #
                #   /catalog        the endpoint answers 400 on that path
                #   CATALOG_PROPS   declared here and exported by nothing, and
                #                   an unset ref is fatal at run time
                #   append          needs a landed prefix, and paired with
                #                   extract-ingest it can never work at all
                #
                # Nothing checked any of it, so four pipelines were unrunnable
                # from the day they were written.
                "catalog_uri": "http://localhost:8181",
                "load_mode": "upsert",
                "load_keys": ["customer_id"],
                "accepted_by": "e2e-harness",
                "dq_rules": [{"check": "row_count_min", "value": 1, "on_fail": "fail"}],
            }
            call("PUT", f"/v1/drafts/{draft['name']}", draft)
            out = call("GET", f"/v1/drafts/{draft['name']}/contract")

            row["valid"] = out["validation"]["ok"]
            row["fingerprint"] = next(
                (l.split("fingerprint: ")[1] for l in out["validation"]["detail"].splitlines()
                 if "fingerprint:" in l), "-")
            row["issues"] += out.get("warnings", [])
            if not row["valid"]:
                row["issues"].append(out["validation"]["detail"][:200])
            (DATA / f"contract-{fmt['name']}.yaml").write_text(out["yaml"])
        except Exception as exc:
            row["issues"].append(str(exc))
            row["valid"] = False
        results.append(row)

    print(f"\n{'format':<9} {'decoder':<13} {'cols':>4} {'valid':>6}  {'masked columns':<34} fingerprint")
    print("-" * 116)
    for r in results:
        print(f"{r['format']:<9} {r.get('decoder','-'):<13} {r.get('columns',0):>4} "
              f"{str(r.get('valid')):>6}  {','.join(r.get('masked', []))[:33]:<34} "
              f"{r.get('fingerprint','-')[:24]}")

    fps = {r.get("fingerprint") for r in results if r.get("valid")}
    print()
    if len(fps) == 1:
        print(f"All valid contracts share one schema fingerprint: {fps.pop()[:40]}")
    else:
        print(f"Fingerprints differ across formats ({len(fps)}) — schemas are not identical:")
        for r in results:
            print(f"   {r['format']:<9} {r.get('fingerprint','-')[:40]}")

    issues = [(r["format"], i) for r in results for i in r["issues"]]
    if issues:
        print(f"\n{len(issues)} issue(s):")
        for fmt, i in issues:
            print(f"   [{fmt}] {i[:160]}")
    else:
        print("\nno issues")
    return 0


if __name__ == "__main__":
    sys.exit(main())
