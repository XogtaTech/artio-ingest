"""Populate the enterprise engines: SQL Server, Oracle, DB2.

These are the three artio-extract has always had drivers for and the authoring
API could not sample, so they were absent from the first scale run. The API now
samples through artio-extract, which is what makes them authorable at all.

Each engine gets the same 18-table EMR schema with its own prefix, so a table
name says which engine produced it.
"""

from __future__ import annotations

import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import importlib
import os

# nosemgrep: python.lang.security.audit.non-literal-import.non-literal-import -- module name is SCALE_SCHEMA (emr_schema or bank_schema) set by whoever runs this loader; resolves beside this script (sys.path[0])
S = importlib.import_module(os.environ.get("SCALE_SCHEMA", "emr_schema"))
import make_sources as M

# Type mapping per engine. Written out rather than derived: each of these
# engines spells at least one of them differently, and guessing produces a
# table that loads and then fails on the first wide value.
TYPES = {
    "sqlserver": {"INT": "INT", "VARCHAR": "VARCHAR({n})", "DECIMAL": "DECIMAL({p},{s})"},
    "oracle": {"INT": "NUMBER(10)", "VARCHAR": "VARCHAR2({n})", "DECIMAL": "NUMBER({p},{s})"},
    "db2": {"INT": "INTEGER", "VARCHAR": "VARCHAR({n})", "DECIMAL": "DECIMAL({p},{s})"},
}


def sql_type(coltype: str, engine: str) -> str:
    t = TYPES[engine]
    if coltype == "INT":
        return t["INT"]
    if coltype.startswith("VARCHAR"):
        n = coltype[coltype.index("(") + 1:coltype.index(")")]
        return t["VARCHAR"].format(n=n)
    if coltype.startswith("DECIMAL"):
        inner = coltype[coltype.index("(") + 1:coltype.index(")")]
        p, s = inner.split(",")
        return t["DECIMAL"].format(p=p, s=s)
    return coltype


def create_sql(table: str, prefix: str, engine: str) -> str:
    cols = [f"{name} {sql_type(coltype, engine)}"
            for name, coltype, _, _ in S.TABLES[table]]
    pk = S.primary_key(table)
    return f"CREATE TABLE {prefix}_{table} ({', '.join(cols)}, PRIMARY KEY ({pk}))"


def load_oracle():
    import oracledb
    conn = oracledb.connect(user="system", password="artio",
                            dsn="localhost:55544/FREEPDB1")
    cur = conn.cursor()
    prefix = S.PREFIX["oracle"]
    for table in S.TABLES:
        try:
            # nosemgrep: python.lang.security.audit.formatted-sql-query.formatted-sql-query, python.sqlalchemy.security.sqlalchemy-execute-raw-query.sqlalchemy-execute-raw-query -- prefix_table from the schema module's PREFIX/TABLES constants, not data
            cur.execute(f"DROP TABLE {prefix}_{table} CASCADE CONSTRAINTS")
        except Exception:  # noqa: BLE001 - absent table is the normal case
            pass
        cur.execute(create_sql(table, prefix, "oracle"))
        cols = [c[0] for c in S.TABLES[table]]
        marks = ",".join(f":{i+1}" for i in range(len(cols)))
        cur.executemany(f"INSERT INTO {prefix}_{table} VALUES({marks})",  # nosec B608 -- table name from the schema's PREFIX/TABLES constants; values are bound as :n parameters
                        [tuple(r[c] for c in cols) for r in M.rows_for(table)])
    conn.commit()
    conn.close()
    return len(S.TABLES)


def load_sqlserver():
    import pymssql
    conn = pymssql.connect(server="localhost", port=55543, user="sa",
                           password="Artio_Passw0rd!", database="master")
    cur = conn.cursor()
    prefix = S.PREFIX["sqlserver"]
    for table in S.TABLES:
        cur.execute(f"IF OBJECT_ID('{prefix}_{table}','U') IS NOT NULL "
                    f"DROP TABLE {prefix}_{table}")
        cur.execute(create_sql(table, prefix, "sqlserver"))
        cols = [c[0] for c in S.TABLES[table]]
        marks = ",".join(["%s"] * len(cols))
        cur.executemany(f"INSERT INTO {prefix}_{table} VALUES({marks})",  # nosec B608 -- table name from the schema's PREFIX/TABLES constants; values are bound as %s parameters
                        [tuple(r[c] for c in cols) for r in M.rows_for(table)])
    conn.commit()
    conn.close()
    return len(S.TABLES)


def load_db2():
    import ibm_db_dbi
    conn = ibm_db_dbi.connect(
        "DATABASE=emr;HOSTNAME=localhost;PORT=55545;PROTOCOL=TCPIP;"
        "UID=db2inst1;PWD=artiopass;", "", "")
    cur = conn.cursor()
    prefix = S.PREFIX["db2"]
    for table in S.TABLES:
        try:
            # nosemgrep: python.lang.security.audit.formatted-sql-query.formatted-sql-query, python.sqlalchemy.security.sqlalchemy-execute-raw-query.sqlalchemy-execute-raw-query -- prefix_table from the schema module's PREFIX/TABLES constants, not data
            cur.execute(f"DROP TABLE {prefix}_{table}")
        except Exception:  # noqa: BLE001
            pass
        cur.execute(create_sql(table, prefix, "db2"))
        cols = [c[0] for c in S.TABLES[table]]
        marks = ",".join(["?"] * len(cols))
        cur.executemany(f"INSERT INTO {prefix}_{table} VALUES({marks})",  # nosec B608 -- table name from the schema's PREFIX/TABLES constants; values are bound as ? parameters
                        [tuple(r[c] for c in cols) for r in M.rows_for(table)])
    conn.commit()
    conn.close()
    return len(S.TABLES)


def main():
    for name, fn in (("oracle", load_oracle),
                     ("sqlserver", load_sqlserver),
                     ("db2", load_db2)):
        try:
            n = fn()
            print(f"  {name:<10} {n} tables loaded")
        except Exception as exc:  # noqa: BLE001 - one engine must not stop the rest
            print(f"  {name:<10} FAILED: {type(exc).__name__}: {str(exc)[:200]}")


if __name__ == "__main__":
    main()
