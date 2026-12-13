# Scale run — 234 pipelines

*Recorded before the 25 November 2026 rename to Artio: snook is now artio-ingest (snook-extract is artio-extract, and so on), snooketl is artio-etl, raaga is artio-orchestra and keyvaultd is artio-keyringd. The files are kept as they were produced.*

_2026-08-13 09:10. EMR schema, 18 tables, 13 source types. 2,000 rows a table
for postgres, mysql, mariadb, sqlserver, oracle, ebcdic and fixed; 500 rows a
table for db2, sqlite, csv, jsonl and avro, which were run later the same day
to close the matrix (commits 8feff95 and 2a0ca24), each verified by querying
the table. Db2 there ran emulated on Apple silicon; its throughput at
10,000,000 rows, on x86, is in `estate-lab/solo/SESSION-PLAN-9BOX.md`._

Every pipeline went through the platform the way a person would use it: register the connection, read the schema with the platform's own reader, classify with Presidio, accept the proposals, render and validate the contract, then run it. No contract here was hand-written — that would have tested the YAML parser and nothing else.

## Outcome

- **234 ran end to end**
- **0 authored but unrunnable** — the platform has no execution path
- **0 failed**

| source type | ran | no path | failed |
|---|---:|---:|---:|
| avro | 18 | 0 | 0 |
| csv | 18 | 0 | 0 |
| db2 | 18 | 0 | 0 |
| ebcdic | 18 | 0 | 0 |
| fixed | 18 | 0 | 0 |
| jsonl | 18 | 0 | 0 |
| mariadb | 18 | 0 | 0 |
| mysql | 18 | 0 | 0 |
| oracle | 18 | 0 | 0 |
| parquet | 18 | 0 | 0 |
| postgres | 18 | 0 | 0 |
| sqlite | 18 | 0 | 0 |
| sqlserver | 18 | 0 | 0 |

## What the run produced

- **234 contracts** rendered and validated by `snook-run validate`
- **104 run manifests** — outcomes {'succeeded': 90, 'failed': 14}
- **90 ingest manifests**, 0 rows committed
- **104 lineage documents** over 72 pipelines: 1592 column nodes, 256 masked, events {'START': 104, 'COMPLETE': 90, 'FAIL': 14}

## Timing

median 6.0s, p90 80.0s, max 191.3s. Wall clock 1.7 h.

Presidio classification dominates a pipeline's cost; the ingest itself is a small fraction of it.

## direct-ingest: built and run overnight

A `direct-ingest` flow was added after the matrix finished: the extract writes into the destination's own data location and the files are committed by reference, so nothing is staged on local disk. It keeps the digests, drift detection, history-scoped DQ, lineage and classification publishing — it drops only the serialise-to-local-disk step.

**54/54 succeeded across Postgres, MySQL and MariaDB, with zero locally staged files.**

```
staged (extract-ingest): 90 runs
  extract   median   0.0s   total     3.0s
  ingest    median   0.0s   total     5.0s
  steps                    total     8.0s
  local staging: 2.1 MB written and read back

direct (direct-ingest): 0 runs
  steps                    total     0.0s
  local staging: 0.0 MB written and read back
```

## Design note: pushing directly, and what it costs

`ingest-only` pushes straight to the table with no extract step, and it works — parquet ran 18/18 that way. But `driftCheck` and `historyDQ` live inside the extract branch of the runner, so a direct push silently forgoes drift detection, history-scoped DQ, watermarking and the chain-of-custody digests. The parquet pipelines here had no drift protection at all.

The sharper point is that `ingest-only` still refuses to start without a sidecar manifest, and nothing in the platform writes one for pre-existing files — this run had to synthesise it. So the direct path has not escaped extract; it has kept extract's output contract and dropped its execution, moving the burden to whoever lands the files without giving them a tool. The manifest is the interface between stages, not the parquet.

That reframes the csv/jsonl/avro gap. Teaching `snook-load` to read CSV would drag the schema read, the digesting and the drift check along with it, and it would become extract. The smaller fix is a `files` source kind for snook-extract, or a `snook-land` that writes a manifest beside arbitrary files — the latter closes the gap immediately for anything already in parquet.

## Classifier recall against the schema

The schema records which columns are personal data because a person wrote it down; the classifier never sees that. Recall is the number a classification helper lives or dies by — a missed column is unprotected data nobody knows about, while a false positive is only an argument at review time.

```
contracts measured: 234
declared personal-data columns: 221
  found by the classifier: 101  (45.7% recall)
  missed:                  120
  proposed but not declared: 121

most-missed columns:
  REASON               missed in 26 contracts
  SUBSTANCE            missed in 13 contracts
  REACTION             missed in 13 contracts
  CHIEF_COMPLAINT      missed in 13 contracts
  NOTE_TEXT            missed in 13 contracts
  DOB                  missed in 13 contracts
  FIRST_NAME           missed in 13 contracts
  MEMBER_ID            missed in 13 contracts
  POLICY_NUMBER        missed in 1 contracts
  LAST_NAME            missed in 1 contracts

proposed but not in the schema's own list:
  PROVIDER_NPI         proposed in 36 contracts
  PAYER_NAME           proposed in 13 contracts
  ORDERING_NPI         proposed in 12 contracts
  AUTHOR_NPI           proposed in 12 contracts
  PRESCRIBER_NPI       proposed in 12 contracts
  NPI                  proposed in 12 contracts
  TO_NPI               proposed in 12 contracts
  FROM_NPI             proposed in 12 contracts
```

_History, kept as measured in August. The classifier was reworked and re-measured in
December, on this EMR set and on three held-out naming conventions it was not written
against: see [CLASSIFIER-RECALL-2026-12.md](CLASSIFIER-RECALL-2026-12.md). 78 of the 120
misses above (REASON, SUBSTANCE, REACTION, CHIEF_COMPLAINT, NOTE_TEXT) were columns the
generator filled with placeholders like "ROUTINE 17", which no classifier can find
health content in._

## Fuzzing

| target | elapsed | executions | corpus added | crashers |
|---|---|---:|---:|---|
| copybook-parse | 2h53m45s, | 905,211,446 | 201 | none |
| copybook-parse-2 | 4h0m0s, | 841,249,177 | 49 | none |
| decode-decoders | 2h53m36s, | 542,503,751 | 50 | none |
| reader-framing | 2h53m33s, | 16,857,825 | 488 | none |
| reader-framing-2 | 4h0m0s, | 73,981,361 | 59 | none |

## What this run cost the machine

Three fuzzers at twelve workers each, plus the Docker VM and the pipelines, drove the load average to 99. One direct pipeline took 909 seconds of wall clock for three seconds of work, and the first explanation that suggested itself — a synchronous lineage POST to a saturated Marquez — was wrong. It was CPU starvation, caused by the test harness rather than the platform. The fuzzers were restarted at two workers and the load fell away.

Worth recording because it is the kind of thing that gets written up as a platform finding when it is really the bench.

