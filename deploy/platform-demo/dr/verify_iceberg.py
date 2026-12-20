"""Every table of the primary catalog is in the replica, at the same snapshot.

    verify_iceberg.py <primary uri> <replica uri> <namespace>...

For each table: the replica has it, its current snapshot is the primary's
(same id, same row count), and its schema has the same columns. Prints one
line a namespace and exits 1 on any difference, naming the table.
"""

import json
import sys
import urllib.error
import urllib.parse
import urllib.request


def get(uri: str, path: str):
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- uri is the <primary uri>/<replica uri> argument the DR drill passes; path parts are urllib.parse.quote()d
    with urllib.request.urlopen(f"{uri}/v1/{path}", timeout=30) as r:  # nosec B310 -- uri is the <primary uri>/<replica uri> argument the DR drill passes; path parts are urllib.parse.quote()d
        return json.load(r)


def tables(uri: str, ns: str):
    q = urllib.parse.quote(ns.replace(".", "\x1f"))
    return sorted(t["name"] for t in get(uri, f"namespaces/{q}/tables").get("identifiers", []))


def state(uri: str, ns: str, table: str):
    q = urllib.parse.quote(ns.replace(".", "\x1f"))
    m = get(uri, f"namespaces/{q}/tables/{urllib.parse.quote(table)}")["metadata"]
    sid = m.get("current-snapshot-id")
    snap = next((s for s in m.get("snapshots", []) if s["snapshot-id"] == sid), None)
    rows = int(snap["summary"].get("total-records", -1)) if snap else 0
    schema = next(s for s in m["schemas"] if s["schema-id"] == m["current-schema-id"])
    cols = [(f["name"], json.dumps(f["type"], sort_keys=True)) for f in schema["fields"]]
    return sid, rows, cols


def main() -> int:
    primary, replica, namespaces = sys.argv[1], sys.argv[2], sys.argv[3:]
    bad, total_tables, total_rows = [], 0, 0
    for ns in namespaces:
        names = tables(primary, ns)
        try:
            have = set(tables(replica, ns))
        except urllib.error.HTTPError:
            have = set()
        n_rows = 0
        for t in names:
            if t not in have:
                bad.append(f"{ns}.{t}: not in the replica")
                continue
            p, r = state(primary, ns, t), state(replica, ns, t)
            if p[0] != r[0]:
                bad.append(f"{ns}.{t}: snapshot {r[0]} in the replica, {p[0]} in the primary")
            if p[1] != r[1]:
                bad.append(f"{ns}.{t}: {r[1]} rows in the replica, {p[1]} in the primary")
            if p[2] != r[2]:
                bad.append(f"{ns}.{t}: the replica's columns differ from the primary's")
            n_rows += p[1]
        total_tables += len(names)
        total_rows += n_rows
        print(f"  {ns:<24} {len(names):>3} tables, {n_rows:>10,} rows: {'same' if not any(b.startswith(ns + '.') for b in bad) else 'DIFFERENT'}")
    for b in bad:
        print(f"  {b}", file=sys.stderr)
    print(f"iceberg: {total_tables} tables, {total_rows:,} rows; "
          + ("the replica matches the primary" if not bad else f"{len(bad)} differences"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
