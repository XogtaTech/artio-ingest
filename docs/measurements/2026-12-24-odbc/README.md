# ODBC through psqlodbc, 24 December 2026

`artio-extract` built with `-tags odbcsql` in a Debian 12 container (unixODBC
2.3.11, psqlodbc 13.02, Unicode driver) against PostgreSQL 17 in another, the
server in the America/New_York zone. The same rows were read through ODBC and
through the native Postgres driver.

`go test -tags odbcsql ./cmd/artio-extract -run ODBC`, which CI's
`extract-postgres` job also runs:

```
--- PASS: TestODBCValues (0.03s)
--- PASS: TestODBCIncrementalAndParallel (0.07s)
--- PASS: TestODBCRefusedPassword (0.01s)
ok  	github.com/xogtatech/artio-ingest/artio-extract/cmd/artio-extract	0.125s
```

- **Values and types**: 17 columns, from `bigint` to `uuid`, an 18,002-character
  text (27,003 UTF-16 units) and an 18,002-byte binary, and a row of NULLs.
- **Incremental**: three windows of 100, 150 and 1 rows over a `timestamp`
  watermark across New York's spring clock change, then an empty one, each
  chained from the last one's manifest. No row missed or read twice.
- **Parallel**: four ranges of a numeric key.
- **Refused password**: told apart from a refused connection.

What the version before this one landed for the same row:

| Column | In the database | Before | Now |
|---|---|---|---|
| `numeric(20,2)` | `123456789012345678.91` | `1.2345678901234568e+17` | `123456789012345678.91` |
| `numeric(38,18)` | `1234567890.123456789012345678` | `1.2345678901234567e+09` | `1234567890.123456789012345678` |
| `timestamp`, host in New York | `2026-03-08 02:30:00.123456` | `2026-03-08T01:30:00.123456-05:00` | `2026-03-08 02:30:00.123456` |
| `time` | `02:30:00.123456` | `0001-01-01T02:30:00-04:56` | `02:30:00.123456` |
| `bigint` | `1` | text, no type recorded | 64-bit integer |

One read of a million rows of five columns took 2.5 s, 4.5 s before; the native
driver took 0.6 s. One run each, containers on a laptop.

**Not covered**: any other ODBC driver or database, Teradata among them; macOS
and Windows; a contract run by artio-run.
