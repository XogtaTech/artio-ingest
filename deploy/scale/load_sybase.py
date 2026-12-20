"""Load the schema into SAP ASE (Sybase) through the in-container isql.

load_db2.py's way, for the same reason: the container already has a working
client, and a Python driver for ASE would be one more thing to install to buy
nothing. Rows go in as a generated script run once by `isql -i`, a batch of
INSERTs between each `go`, since ASE takes one row per INSERT.

The set's tables get a database of their own (emr, bank), as MySQL's do. The
image's entrypoint makes only testdb, on the master device, so the first load
makes a device for the demo's databases and each database on it.
"""

from __future__ import annotations

import os
import pathlib
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import importlib

# nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- benchmark/test harness, not shipped: operator-supplied local endpoints and identifiers
S = importlib.import_module(os.environ.get("SCALE_SCHEMA", "emr_schema"))
import make_sources as M

CONTAINER = "artio-src-sybase"
DB = "emr"
PREFIX = S.PREFIX["sybase"]
BATCH = 250
DEVICE = "artiodata"


def isql(script: str, db: str | None = None) -> subprocess.CompletedProcess:
    """Run a script inside the container as sa; -b leaves headers out, so
    a query's output is its values alone."""
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as fh:
        fh.write(script)
        local = fh.name
    remote = "/tmp/" + pathlib.Path(local).name  # nosec B108 -- benchmark/test harness, not shipped: operator-supplied local endpoints and identifiers
    try:
        subprocess.run(["docker", "cp", local, f"{CONTAINER}:{remote}"], capture_output=True, check=True)
    finally:
        os.unlink(local)
    use = f"-D{db} " if db else ""
    return subprocess.run(
        ["docker", "exec", CONTAINER, "bash", "-c",
         f". /opt/sybase/SYBASE.sh; isql -Usa -PmyPassword -SMYSYBASE {use}-b -w 400 -i {remote}; rc=$?; rm -f {remote}; exit $rc"],
        capture_output=True, text=True)


def errors(out: subprocess.CompletedProcess) -> list[str]:
    """isql exits 0 past a failed statement; the server's message is the
    only sign. A duplicate key (2601) is a row already loaded, not a failure."""
    lines = (out.stdout + out.stderr).splitlines()
    return [l for i, l in enumerate(lines)
            if l.startswith("Msg ") and "Msg 2601," not in l] + (
        # isql dying says nothing on stderr (under emulation it can be
        # killed outright): the exit status and its last words, at least.
        [f"isql exited {out.returncode}: {(out.stderr.strip() or out.stdout.strip())[-200:] or 'no output'}"]
        if out.returncode else [])


def scalar(sql: str, db: str | None = None) -> int:
    out = isql(f"set nocount on\ngo\n{sql}\ngo\n", db)
    vals = [l.strip() for l in out.stdout.splitlines() if l.strip().lstrip("-").isdigit()]
    return int(vals[-1]) if vals else -1


def ensure_database(db: str) -> None:
    """The database, on the demo's device, logging truncated at each
    checkpoint: a load is thousands of small transactions, and a log kept
    whole fills a small database long before its data does."""
    if scalar(f"select count(*) from master..sysdatabases where name = '{db}'") == 1:  # nosec B608 -- benchmark/test harness, not shipped: operator-supplied local endpoints and identifiers
        return
    if scalar(f"select count(*) from master..sysdevices where name = '{DEVICE}'") != 1:  # nosec B608 -- benchmark/test harness, not shipped: operator-supplied local endpoints and identifiers
        out = isql(f"use master\ngo\ndisk init name = '{DEVICE}', "
                   f"physname = '/opt/sybase/data/{DEVICE}.dat', size = '1G'\ngo\n")
        if errors(out):
            raise SystemExit(f"sybase: could not make the device {DEVICE}: {errors(out)[:3]}")
    out = isql(f"use master\ngo\ncreate database {db} on {DEVICE} = '400M'\ngo\n"
               f"exec sp_dboption {db}, 'trunc log on chkpt', true\ngo\n"
               f"exec sp_dboption {db}, 'allow nulls by default', true\ngo\n"
               f"use {db}\ngo\ncheckpoint\ngo\n")
    if errors(out) or scalar(f"select count(*) from master..sysdatabases where name = '{db}'") != 1:  # nosec B608 -- benchmark/test harness, not shipped: operator-supplied local endpoints and identifiers
        raise SystemExit(f"sybase: could not make the database {db}: {errors(out)[:3]}")


def literal(v, coltype: str) -> str:
    # By the column's type, not the value's: the generator gives an _id
    # column a number even where it is declared VARCHAR, and ASE refuses
    # to turn a number into text without a CONVERT.
    if not coltype.startswith("VARCHAR") and isinstance(v, (int, float)):
        return str(v)
    return "'" + str(v).replace("'", "''") + "'"


def count(name: str) -> int:
    return scalar(f"select count(*) from {name}", DB)  # nosec B608 -- benchmark/test harness, not shipped: operator-supplied local endpoints and identifiers


def main():
    ensure_database(DB)
    created = rows_loaded = 0
    for table in S.TABLES:
        types = [(c[0], c[1]) for c in S.TABLES[table]]
        pk = S.primary_key(table)
        # ASE makes a column NOT NULL unless it says otherwise, and the
        # nullability is part of the schema a contract is checked against:
        # every column but the key says NULL, as the other engines have it.
        defs = ", ".join(f"{n} {t} {'NOT NULL' if n == pk else 'NULL'}" for n, t, _, _ in S.TABLES[table])
        name = f"{PREFIX}_{table}"
        out = isql(f"if object_id('{name}') is not null drop table {name}\ngo\n"
                   f"create table {name} ({defs}, primary key ({pk}))\ngo\n", DB)
        if errors(out):
            raise SystemExit(f"sybase: {name}: create failed: {errors(out)[:3]}")
        created += 1
        rows = M.rows_for(table)
        script = []
        for start in range(0, len(rows), BATCH):
            script += [f"insert into {name} values({', '.join(literal(r[c], t) for c, t in types)})"  # nosec B608 -- benchmark/test harness, not shipped: operator-supplied local endpoints and identifiers
                       for r in rows[start:start + BATCH]]
            script.append("go")
        out = isql("\n".join(script) + "\n", DB)
        if out.returncode and not any(l.startswith("Msg ") for l in out.stdout.splitlines()):
            # isql died with no word from the server: under amd64 emulation
            # (Apple silicon without Rosetta) the client crashes now and then.
            # Again is safe: a row already in is a duplicate key, which
            # errors() does not count.
            out = isql("\n".join(script) + "\n", DB)
        if errors(out):
            print(f"  {name}: insert error {errors(out)[0][:200]}")
        have = count(name)
        if have != len(rows):
            raise SystemExit(f"sybase: {name} holds {have} of {len(rows)} rows after the load")
        rows_loaded += have
        print(f"  {name:<22} {have} rows", flush=True)
    print(f"sybase: {created} tables, {rows_loaded} rows")


if __name__ == "__main__":
    main()
