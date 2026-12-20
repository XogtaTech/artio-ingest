"""Source rows for the CDP compatibility run, as a SQLite database.

Usage: python3 seed.py <out.db>

Three tables. `accounts` is the first load; `accounts_change` is the change
batch the upsert applies to it (id 2 renamed, id 6 new). `ints` holds TINYINT
and the unsigned integer types at their extremes (SQLite stores the declared
type as written; MySQL's spelling). The values are the ones read.sql
asserts, so change both together.
"""
import sqlite3
import sys

ACCOUNTS = [
    (1, 10, 100, 1.5, 1000.25, "Ada", b"\x00\x01", "2020-01-31", "1234.56"),
    (2, 10, 200, 2.5, -20.5, "Bob", b"\x02", "2021-02-28", "-98.70"),
    (3, None, None, None, None, None, None, None, None),
    (4, 20, 400, 4.5, 0.0, "Zoë", b"", "2023-04-30", "0.00"),
    (5, -32768, 2147483647, -1.0, 1e300, "Eve", b"\xff", "2024-05-31", "9999999999.99"),
]
CHANGE = [
    (2, 10, 201, 2.5, -20.5, "Bob2", b"\x02", "2021-02-28", "-98.70"),
    (6, 30, 600, 6.5, 6.0, "Fay", b"\x06", "2025-06-30", "6.06"),
]
# The largest UNSIGNED BIGINT SQLite can hold as an integer is 2^63-1; the
# extractor's unit tests take 2^64-1 through a driver that can.
INTS = [
    (1, -128, 0, 0, 0, 0),
    (2, 127, 255, 65535, 4294967295, 9223372036854775807),
    (3, None, None, None, None, None),
]
INTS_DDL = """CREATE TABLE ints (
    id BIGINT NOT NULL,
    t TINYINT,
    ut TINYINT UNSIGNED,
    us SMALLINT UNSIGNED,
    ui INT UNSIGNED,
    ubi BIGINT UNSIGNED
)"""
DDL = """CREATE TABLE {t} (
    id BIGINT NOT NULL,
    branch SMALLINT,
    qty INTEGER,
    rate REAL,
    balance DOUBLE,
    name VARCHAR(40),
    photo BLOB,
    opened DATE,
    amount DECIMAL(12,2)
)"""


def main(path: str) -> None:
    db = sqlite3.connect(path)
    for table, rows in (("accounts", ACCOUNTS), ("accounts_change", CHANGE)):
        # nosemgrep: python.lang.security.audit.formatted-sql-query.formatted-sql-query, python.sqlalchemy.security.sqlalchemy-execute-raw-query.sqlalchemy-execute-raw-query -- test-only: table is 'accounts' or 'accounts_change' from the literal tuple; fixed DDL template
        db.execute(DDL.format(t=table))
        db.executemany(f"INSERT INTO {table} VALUES (?,?,?,?,?,?,?,?,?)", rows)  # nosec B608 -- test-only: table is 'accounts' or 'accounts_change' from the literal tuple; values bound as ? parameters
    db.execute(INTS_DDL)
    db.executemany("INSERT INTO ints VALUES (?,?,?,?,?,?)", INTS)
    db.commit()
    db.close()


if __name__ == "__main__":
    main(sys.argv[1])
