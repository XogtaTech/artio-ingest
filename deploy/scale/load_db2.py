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
import emr_schema as S
import make_sources as M

CONTAINER = "snook-db2"
DB = "EMRDB"
PREFIX = "db2"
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
    remote = "/tmp/" + pathlib.Path(local).name
    subprocess.run(["docker", "cp", local, f"{CONTAINER}:{remote}"],
                   capture_output=True, check=True)
    return subprocess.run(
        ["docker", "exec", CONTAINER, "su", "-", "db2inst1", "-c",
         f"db2 connect to {DB} > /dev/null && db2 -tvf {remote}"],
        capture_output=True, text=True)


def sql_type(coltype: str) -> str:
    if coltype == "INT":
        return "INTEGER"
    return coltype  # VARCHAR(n) and DECIMAL(p,s) are spelled the same


def literal(v) -> str:
    if isinstance(v, (int, float)):
        return str(v)
    return "'" + str(v).replace("'", "''") + "'"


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
        for start in range(0, len(rows), BATCH):
            chunk = rows[start:start + BATCH]
            stmts = "".join(
                f"INSERT INTO {name} VALUES({', '.join(literal(r[c]) for c in cols)});\n"
                for r in chunk)
            out = db2(stmts)
            if "SQLSTATE" in out.stdout and "SQL0000" not in out.stdout:
                bad = [l for l in out.stdout.splitlines() if "SQLSTATE" in l]
                if bad:
                    print(f"  {name}: insert error {bad[0][:160]}")
                    break
        rows_loaded += len(rows)
        print(f"  {name:<22} {len(rows)} rows", flush=True)

    print(f"db2: {created} tables, {rows_loaded} rows")


if __name__ == "__main__":
    main()
