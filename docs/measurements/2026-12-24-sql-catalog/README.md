# The `sql` catalog in an estate, 24 December 2026

`artio-load append -catalog-provider sql` over a SQLite catalog file, the data
and metadata in SeaweedFS over TLS, on the target host of a six-host estate
installed with `release/estate`. Two source hosts extracted and tokenised the
rows; `release/estate/roles/target/load.sh` created each table, appended its
batch and read the table's current snapshot back through the catalog.

Seven tables, 200,000 rows each:

| Table | Snapshot | Data files | Rows the manifest delivered | Records the snapshot holds |
|---|---|---:|---:|---:|
| `bench.day1_src1` | 4479192441217684579 | 6 | 200,000 | 200,000 |
| `bench.d5_src1` | 6187663832917742286 | 6 | 200,000 | 200,000 |
| `bench.d5_mac` | 2254006843234565788 | 1 | 200,000 | 200,000 |
| `bench.d6_src1` | 7137151205503309768 | 6 | 200,000 | 200,000 |
| `bench.d6_mac` | 4336827406426369086 | 1 | 200,000 | 200,000 |
| `bench.f1_src1` | 4644819953334351884 | 6 | 200,000 | 200,000 |
| `bench.f1_mac` | 5316668258212493667 | 1 | 200,000 | 200,000 |

What it covers: creating a table and one append to it, SQLite as the catalog's
database, one loader at a time. The read-back is of the snapshot and its record
counts, not of the rows. `upsert`, `snapshot`, several loaders at once and a
Postgres-backed catalog were not run.
