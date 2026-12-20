"""Load the schema into SAP HANA through the in-container hdbsql.

load_db2.py's way: the container has a working client, so nothing is
installed to load it. Every call signs in with the key ARTIO in the HANA
user's secure store, which platform-demo/estate.sh sets when HANA starts, so
no password is ever on a command line or in a script.

The set's tables go in a schema of their own (EMR, bank's BANK), as HANA
keeps a database's tables apart. Names are unquoted, so HANA keeps them in
upper case: EMR.HAN_PATIENT, PATIENT_ID.
"""

from __future__ import annotations

import os
import pathlib
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import importlib

# nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- module name is SCALE_SCHEMA (emr_schema or bank_schema) set by whoever runs this loader; resolves beside this script (sys.path[0])
S = importlib.import_module(os.environ.get("SCALE_SCHEMA", "emr_schema"))
import make_sources as M

CONTAINER = "artio-src-hana"
SCHEMA = "EMR"
PREFIX = S.PREFIX["hana"]
# Rows an INSERT carries, as SELECTs from DUMMY joined by UNION ALL: HANA
# takes one row per VALUES, and a statement a row is a round trip a row.
BATCH = 200
HDBSQL = "/usr/sap/HXE/HDB90/exe/hdbsql"


def hdbsql(script: str) -> subprocess.CompletedProcess:
    """Run a script of ;-terminated statements, stopping at the first that
    fails (hdbsql's exit status then says so)."""
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as fh:
        fh.write(script)
        local = fh.name
    pathlib.Path(local).chmod(0o644)   # read by the HANA user, not by root
    remote = "/tmp/" + pathlib.Path(local).name  # nosec B108 -- /tmp inside the artio-src-hana container (docker cp target, removed after hdbsql), not a host path
    try:
        subprocess.run(["docker", "cp", local, f"{CONTAINER}:{remote}"], capture_output=True, check=True)
    finally:
        os.unlink(local)
    return subprocess.run(
        ["docker", "exec", CONTAINER, "bash", "-c",
         f"{HDBSQL} -U ARTIO -a -x -m -I {remote}; rc=$?; rm -f {remote}; exit $rc"],
        capture_output=True, text=True)


def scalar(sql: str) -> int:
    out = hdbsql(sql + ";\n")
    vals = [l.strip() for l in out.stdout.splitlines() if l.strip().isdigit()]
    return int(vals[-1]) if out.returncode == 0 and vals else -1


def literal(v, coltype: str) -> str:
    # By the column's type, not the value's: the generator gives an _id
    # column a number even where it is declared VARCHAR, and ASE refuses
    # to turn a number into text without a CONVERT.
    if not coltype.startswith("VARCHAR") and isinstance(v, (int, float)):
        return str(v)
    return "'" + str(v).replace("'", "''") + "'"


def sql_type(coltype: str) -> str:
    return "INTEGER" if coltype == "INT" else coltype   # VARCHAR(n), DECIMAL(p,s) as they are


def count(name: str) -> int:
    return scalar(f"SELECT COUNT(*) FROM {name}")  # nosec B608 -- name is SCHEMA.PREFIX_table from constants and a schema TABLES key, not data


def main():
    if scalar(f"SELECT COUNT(*) FROM SYS.SCHEMAS WHERE SCHEMA_NAME = '{SCHEMA}'") == 0:  # nosec B608 -- SCHEMA is the constant 'EMR' or ehr.py's DATASETS database name, upper-cased
        out = hdbsql(f"CREATE SCHEMA {SCHEMA};\n")
        if out.returncode:
            raise SystemExit(f"hana: could not make the schema {SCHEMA}: {(out.stdout + out.stderr)[-300:]}")
    created = rows_loaded = 0
    for table in S.TABLES:
        cols = [c[0] for c in S.TABLES[table]]
        types = [(c[0], c[1]) for c in S.TABLES[table]]
        pk = S.primary_key(table)
        name = f"{SCHEMA}.{PREFIX}_{table}".upper()
        defs = ", ".join(f"{n} {sql_type(t)}" + (" NOT NULL" if n == pk else "") for n, t, _, _ in S.TABLES[table])
        drop = ""
        if scalar(f"SELECT COUNT(*) FROM SYS.TABLES WHERE SCHEMA_NAME = '{SCHEMA}' "  # nosec B608 -- SCHEMA, PREFIX and table are constants and schema TABLES keys, not data
                  f"AND TABLE_NAME = '{PREFIX.upper()}_{table.upper()}'") > 0:
            drop = f"DROP TABLE {name};\n"
        out = hdbsql(f"{drop}CREATE COLUMN TABLE {name} ({defs}, PRIMARY KEY ({pk}));\n")
        if out.returncode:
            raise SystemExit(f"hana: {name}: create failed: {(out.stdout + out.stderr)[-300:]}")
        created += 1
        rows = M.rows_for(table)
        stmts = []
        for start in range(0, len(rows), BATCH):
            selects = " UNION ALL ".join(
                "SELECT " + ", ".join(literal(r[c], t) for c, t in types) + " FROM DUMMY"  # nosec B608 -- every value goes through literal(), which doubles single quotes; column types from the schema TABLES constant
                for r in rows[start:start + BATCH])
            stmts.append(f"INSERT INTO {name} ({', '.join(cols)}) {selects};")
        out = hdbsql("\n".join(stmts) + "\n")
        if out.returncode:
            print(f"  {name}: insert error {(out.stdout + out.stderr).strip()[-300:]}")
        have = count(name)
        if have != len(rows):
            raise SystemExit(f"hana: {name} holds {have} of {len(rows)} rows after the load")
        rows_loaded += have
        print(f"  {name:<22} {have} rows", flush=True)
    print(f"hana: {created} tables, {rows_loaded} rows")


if __name__ == "__main__":
    main()
