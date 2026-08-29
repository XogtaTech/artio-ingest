# Guide contracts

Seven rendered contracts, one per source shape the authoring UI can produce.
They were written by the UI and kept because a rendered contract is the
product's actual output — the thing an operator commits and `snook-run` reads —
and nothing else in this repository holds a full example of each shape.

| Contract | Source kind | Fields | What it covers |
|---|---|---|---|
| `customers_csv.yaml` | files | 5 | delimited text |
| `customers_jsonl.yaml` | files | 5 | line-delimited JSON |
| `customers_parquet.yaml` | files | 5 | already-columnar input |
| `customers_fixed.yaml` | unload | 10 | fixed-width records |
| `customers_ebcdic.yaml` | unload | 5 | copybook + cp037 EBCDIC |
| `customers_10m_protected.yaml` | unload | 11 | EBCDIC carrying a tokenization block |
| `customers_postgres.yaml` | sql | 10 | a live relational source |

All seven are `load.mode: append`.

## The paths in them are not portable

Every `source.data`, `source.copybook` and `source.query` points at
`~/snook-guide-data`, the machine these were authored on. That directory is
generated — see `../generate.py` and `../make_sources.py` — and is not
committed, because it is fixtures rather than source.

So these run only after the fixtures are regenerated and the paths corrected.
They are kept as reference and as a regression corpus for `import_contract`:
each one is a real document the loader must still read back into an editable
draft, which is the check that the authoring round trip has not drifted.
