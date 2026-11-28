# Guide contracts

Seven rendered contracts, one per source shape the authoring UI can produce.
They were written by the UI and kept because a rendered contract is the
product's actual output — the thing an operator commits and `artio-run` reads —
and nothing else in this repository holds a full example of each shape.

| Contract | Source kind | Fields | What it covers |
|---|---|---|---|
| `customers_csv.yaml` | files | 5 | delimited text |
| `customers_jsonl.yaml` | files | 5 | line-delimited JSON |
| `customers_parquet.yaml` | files | 5 | already-columnar input |
| `customers_fixed.yaml` | unload | 5 | ASCII fixed-width records, laid out by an inline `layout` rather than a copybook |
| `customers_ebcdic.yaml` | unload | 5 | copybook + cp037 EBCDIC |
| `customers_10m_protected.yaml` | unload | 8 | copybook + cp037 EBCDIC with numeric fields and a tokenization block (`vault-token`, `fpe`) |
| `customers_postgres.yaml` | sql | 10 | a live relational source, `dsn_ref: env:ARTIO_DSN_PATIENTS` |

All seven are `load.mode: append` into `guide.<name>` on a REST catalog at
`http://localhost:8181`, with `create_if_absent: true`.

## The paths in them are not portable

Every `source.path` (files), `source.data` and `source.copybook` (unload)
points at `/home/artio/artio-guide-data`, the machine these were authored
on; only the Postgres contract carries no path, taking its DSN from the
environment. That directory is not committed, because it is fixtures rather
than source. The five-column files are what `../make_sources.py` produces
(default `--out deploy/testbed/data`) and `../generate.py` the classifiable
ten-column set; `customers.txt` and the ten-million-row `customer10m.dat`
and its copybook are not produced by anything in this repository.

So these run only after the fixtures are regenerated and the paths corrected.
They are kept as reference and as a regression corpus for `import_contract`
(`artio-ingest-api/src/artio_ingest_api/contracts.py`): each one is a real document the
loader must still read back into an editable draft, which is the check that
the authoring round trip has not drifted.
