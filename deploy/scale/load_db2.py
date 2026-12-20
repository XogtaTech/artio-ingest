"""Load the EMR schema into DB2 through the in-container CLI.

No Python DB2 driver is used, and none needs to be. ibm_db wants the same IBM
CLI driver the Go build needs, and installing a second copy of it to run the
setup would be work that buys nothing — the container already has a working
`db2` client inside it. This is how accio did it too.

Rows go in through a generated SQL script piped to `db2 -tvf`, in batches,
because a few thousand individual round trips through `docker exec` is slower
than writing a file and running it once.
"""

from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import importlib
import os

# nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- module name is SCALE_SCHEMA (emr_schema or bank_schema) set by whoever runs this loader; resolves beside this script (sys.path[0])
S = importlib.import_module(os.environ.get("SCALE_SCHEMA", "emr_schema"))
import make_sources as M

CONTAINER = "artio-db2"
DB = "EMRDB"
PREFIX = S.PREFIX["db2"]
BATCH = 250


def db2(script: str) -> subprocess.CompletedProcess:
    """Run a SQL script inside the container as the instance owner."""
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as fh:
        fh.write(script)
        local = fh.name
    # tempfile creates at mode 0600 and docker cp preserves it, so the file
    # lands unreadable by db2inst1 and the CLP answers DB21005E — which looks
    # nothing like a SQL error and is easy to skim past.
    pathlib.Path(local).chmod(0o644)
    remote = "/tmp/" + pathlib.Path(local).name  # nosec B108 -- /tmp inside the artio-db2 container (docker cp target), not a host path; name is a NamedTemporaryFile basename
    subprocess.run(["docker", "cp", local, f"{CONTAINER}:{remote}"],
                   capture_output=True, check=True)
    return subprocess.run(
        ["docker", "exec", CONTAINER, "su", "-", "db2inst1", "-c",
         # db2profile by hand: a login shell is not one under Rosetta, where
         # argv[0] is not preserved, and db2 is then not on the PATH.
         f". ~/sqllib/db2profile; db2 connect to {DB} > /dev/null && db2 -tvf {remote}"],
        capture_output=True, text=True)


def sql_type(coltype: str) -> str:
    if coltype == "INT":
        return "INTEGER"
    return coltype  # VARCHAR(n) and DECIMAL(p,s) are spelled the same


def literal(v) -> str:
    if isinstance(v, (int, float)):
        return str(v)
    return "'" + str(v).replace("'", "''") + "'"


def count(name: str) -> int:
    """The rows the table holds, as Db2 answers: the line under the dashes."""
    for _ in range(3):
        out = db2(f"SELECT COUNT(*) FROM {name};\n").stdout.splitlines()  # nosec B608 -- name is PREFIX plus a key of the schema module's TABLES constant, not data
        lines = [l.strip() for l in out]
        dash = next((i for i, l in enumerate(lines) if l and set(l) == {"-"}), None)
        if dash is not None and dash + 1 < len(lines) and lines[dash + 1].isdigit():
            return int(lines[dash + 1])
    return -1


def main():
    created = rows_loaded = 0
    for table in S.TABLES:
        cols = [c[0] for c in S.TABLES[table]]
        # DB2 requires a primary key column to be declared NOT NULL. Postgres,
        # MySQL and SQL Server all imply it; DB2 rejects the CREATE with
        # SQL0542N and, if nobody is reading the output carefully, leaves you
        # with a schema that silently has no tables in it.
        pk = S.primary_key(table)
        defs = ", ".join(
            f"{n} {sql_type(t)}" + (" NOT NULL" if n == pk else "")
            for n, t, _, _ in S.TABLES[table])
        name = f"{PREFIX}_{table}"

        ddl = (f"DROP TABLE {name};\n"
               f"CREATE TABLE {name} ({defs}, PRIMARY KEY ({S.primary_key(table)}));\n")
        result = db2(ddl)
        # The exit code first. Two earlier versions of this check read stdout
        # for particular SQL codes and both reported eighteen tables loaded
        # into a database that had none — once past SQL0542N, once past a file
        # the CLP could not even open. The CLP sets a non-zero status for all
        # of it, and that is the thing to look at.
        if result.returncode != 0 and "DB20000I" not in result.stdout.split("CREATE TABLE")[-1]:
            print(f"  {name}: DDL failed (exit {result.returncode})\n"
                  f"{result.stdout[-300:]}")
            continue
        created += 1

        rows = M.rows_for(table)
        # Counted, not assumed. Emulated on Apple silicon the CLP now and then
        # dies mid-batch (exit 139) and a batch goes missing with nothing said;
        # the loader once reported 2,000 rows into a table that held 1,750.
        # A short table is loaded again whole: the primary key refuses the
        # rows already there and lets in only the ones that are missing.
        have = 0
        for attempt in range(4):
            if attempt:
                print(f"  {name}: {have} of {len(rows)} rows after attempt {attempt}; loading again", flush=True)
            for start in range(0, len(rows), BATCH):
                chunk = rows[start:start + BATCH]
                stmts = "".join(
                    f"INSERT INTO {name} VALUES({', '.join(literal(r[c]) for c in cols)});\n"  # nosec B608 -- name from the schema's PREFIX/TABLES constants; every value goes through literal(), which doubles single quotes
                    for r in chunk)
                out = db2(stmts)
                errors = [l for l in out.stdout.splitlines()
                          if "SQLSTATE" in l and "23505" not in l and "SQL0000" not in l]
                if attempt == 0 and errors:
                    print(f"  {name}: insert error {errors[0][:160]}")
            have = count(name)
            if have == len(rows):
                break
        if have != len(rows):
            raise SystemExit(f"db2: {name} holds {have} of {len(rows)} rows after four loads")
        rows_loaded += have
        print(f"  {name:<22} {have} rows", flush=True)

    print(f"db2: {created} tables, {rows_loaded} rows")


if __name__ == "__main__":
    main()
