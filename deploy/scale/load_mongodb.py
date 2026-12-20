"""Load the schema into MongoDB with pymongo.

The set's tables go in a database of their own (emr, bank's bank), a
collection a table, named as the other engines name their tables
(mgo_patient). Each collection is dropped and made again on every load.

A row is a document: _id first, then every column as a field in the schema's
order, which is the order the mongodb connector reports its columns in (it
takes them from the first document). _id is the row's primary key, so the
connector's key (it reports _id) is the table's own and a merge on it is
stable. Every table here has a single-column key (the schema's first
column); a composite one would want _id a sub-document of its columns, which
the connector reads back as JSON text.

The types are chosen so what the connector reads back is what the SQL
engines give for the same row:
  INT            int64        -> decimal digits
  DECIMAL(p,s)   Decimal128, at the column's scale (12.50, not 12.5)
                              -> plain notation with that scale
  VARCHAR(n)     string       -> as it is; the dates and timestamps are
                                 VARCHAR in the schema, so they stay text
                                 (2026-03-04, 2026-03-04T10:15:00) rather
                                 than becoming BSON dates the connector would
                                 render as RFC 3339
A NULL is a field left out, which the connector reads as absent; the
generator writes none.

The password comes from the caller (platform-demo/ehr/ehr.py sets PASSWORD
from the environment env.sh makes) and is never printed.
"""

from __future__ import annotations

import decimal
import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import importlib

# nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- module name is SCALE_SCHEMA (emr_schema or bank_schema) set by whoever runs this loader; resolves beside this script (sys.path[0])
S = importlib.import_module(os.environ.get("SCALE_SCHEMA", "emr_schema"))
import make_sources as M

HOST, PORT, USER = "127.0.0.1", 55548, "root"
DB = "emr"
PREFIX = S.PREFIX["mongodb"]
PASSWORD = os.environ.get("ARTIO_MONGODB_PASSWORD", "")


def client():
    import pymongo
    if not PASSWORD:
        raise SystemExit("mongodb: no password; source platform-demo/env.sh (it sets EHR_DSN_MONGODB)")
    return pymongo.MongoClient(host=HOST, port=PORT, username=USER, password=PASSWORD, authSource="admin",
                               directConnection=True, serverSelectionTimeoutMS=15000)


def field(v, coltype: str):
    """A value as its column's type has it (not as the generator made it:
    an _id column declared VARCHAR is given a number)."""
    from bson.decimal128 import Decimal128
    from bson.int64 import Int64
    if coltype == "INT":
        return Int64(int(v))
    if coltype.startswith("DECIMAL"):
        scale = int(coltype[coltype.index(",") + 1:coltype.index(")")]) if "," in coltype else 0
        return Decimal128(decimal.Decimal(str(v)).quantize(decimal.Decimal(1).scaleb(-scale)))
    return str(v)


def document(table: str, row: dict) -> dict:
    types = {c[0]: c[1] for c in S.TABLES[table]}
    pk = S.primary_key(table)
    doc = {"_id": field(row[pk], types[pk])}
    for name, coltype, _, _ in S.TABLES[table]:
        if row.get(name) is not None:
            doc[name] = field(row[name], coltype)
    return doc


def main():
    with client() as c:
        db = c[DB]
        created = rows_loaded = 0
        for table in S.TABLES:
            name = f"{PREFIX}_{table}"
            db.drop_collection(name)
            rows = M.rows_for(table)
            if rows:
                db[name].insert_many([document(table, r) for r in rows], ordered=True)
            created += 1
            have = db[name].count_documents({})
            if have != len(rows):
                raise SystemExit(f"mongodb: {DB}.{name} holds {have} of {len(rows)} documents after the load")
            rows_loaded += have
            print(f"  {DB}.{name:<22} {have} rows", flush=True)
    print(f"mongodb: {created} collections, {rows_loaded} rows")


def change(tables: list[str], value: str) -> dict[str, int]:
    """Every 20th row (its key a multiple of 20) of each table given, its
    updated_ts set to value: the same rows the SQL engines' MOD(pk, 20) = 0
    picks. Returns the rows matched per table."""
    counts = {}
    with client() as c:
        for t in tables:
            pk = S.primary_key(t)
            res = c[DB][f"{PREFIX}_{t}"].update_many({pk: {"$mod": [20, 0]}}, {"$set": {"updated_ts": value}})
            counts[t] = res.matched_count
    return counts


if __name__ == "__main__":
    main()
