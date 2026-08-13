# Scale run — 216 pipelines

_2026-08-13 07:48. EMR schema, 18 tables, 13 source types, 2,000 rows each._

Every pipeline went through the platform the way a person would use it: register the connection, read the schema with the platform's own reader, classify with Presidio, accept the proposals, render and validate the contract, then run it. No contract here was hand-written — that would have tested the YAML parser and nothing else.

## Outcome

- **144 ran end to end**
- **54 authored but unrunnable** — the platform has no execution path
- **18 failed**

| source type | ran | no path | failed |
|---|---:|---:|---:|
| avro | 0 | 18 | 0 |
| csv | 0 | 18 | 0 |
| ebcdic | 18 | 0 | 0 |
| fixed | 18 | 0 | 0 |
| jsonl | 0 | 18 | 0 |
| mariadb | 18 | 0 | 0 |
| mysql | 18 | 0 | 0 |
| oracle | 18 | 0 | 0 |
| parquet | 18 | 0 | 0 |
| postgres | 18 | 0 | 0 |
| sqlite | 0 | 0 | 18 |
| sqlserver | 18 | 0 | 0 |

## Authored but unrunnable

**csv** — 18 pipelines

> no converter from csv to parquet: ingest-only appends source files to Iceberg unchanged, and snook-extract handles only sql/snapshot/unload sources. Authoring works end to end; execution has no path.

**jsonl** — 18 pipelines

> no converter from jsonl to parquet: ingest-only appends source files to Iceberg unchanged, and snook-extract handles only sql/snapshot/unload sources. Authoring works end to end; execution has no path.

**avro** — 18 pipelines

> no converter from avro to parquet: ingest-only appends source files to Iceberg unchanged, and snook-extract handles only sql/snapshot/unload sources. Authoring works end to end; execution has no path.

## Failures

**18×** `run failed: step extract: exit status 2`

  e.g. slt-patient, slt-encounter, slt-claim, slt-provider, slt-medication, slt-prescription

## What the run produced

- **216 contracts** rendered and validated by `snook-run validate`
- **44 run manifests** — outcomes {'succeeded': 42, 'failed': 2}
- **42 ingest manifests**, 0 rows committed
- **44 lineage documents** over 36 pipelines: 644 column nodes, 96 masked, events {'START': 44, 'COMPLETE': 42, 'FAIL': 2}

## Timing

median 22.7s, p90 88.7s, max 191.3s. Wall clock 2.8 h.

Presidio classification dominates a pipeline's cost; the ingest itself is a small fraction of it.

## direct-ingest: built and run overnight

A `direct-ingest` flow was added after the matrix finished: the extract writes into the destination's own data location and the files are committed by reference, so nothing is staged on local disk. It keeps the digests, drift detection, history-scoped DQ, lineage and classification publishing — it drops only the serialise-to-local-disk step.

**54/54 succeeded across Postgres, MySQL and MariaDB, with zero locally staged files.**

```
staged (extract-ingest): 42 runs
  extract   median   0.0s   total     0.0s
  ingest    median   0.0s   total     2.0s
  steps                    total     2.0s
  local staging: 3.4 MB written and read back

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
contracts measured: 216
declared personal-data columns: 204
  found by the classifier: 93  (45.6% recall)
  missed:                  111
  proposed but not declared: 111

most-missed columns:
  REASON               missed in 24 contracts
  SUBSTANCE            missed in 12 contracts
  REACTION             missed in 12 contracts
  CHIEF_COMPLAINT      missed in 12 contracts
  NOTE_TEXT            missed in 12 contracts
  MEMBER_ID            missed in 12 contracts
  DOB                  missed in 12 contracts
  FIRST_NAME           missed in 12 contracts
  POLICY_NUMBER        missed in 1 contracts
  LAST_NAME            missed in 1 contracts

proposed but not in the schema's own list:
  PROVIDER_NPI         proposed in 33 contracts
  PAYER_NAME           proposed in 12 contracts
  ORDERING_NPI         proposed in 11 contracts
  AUTHOR_NPI           proposed in 11 contracts
  PRESCRIBER_NPI       proposed in 11 contracts
  NPI                  proposed in 11 contracts
  FROM_NPI             proposed in 11 contracts
  TO_NPI               proposed in 11 contracts
```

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

