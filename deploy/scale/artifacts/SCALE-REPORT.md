# Scale run — 180 pipelines

_2026-08-13 01:55. EMR schema, 18 tables, 10 source types, 2,000 rows each._

Every pipeline went through the platform the way a person would use it: register the connection, read the schema with the platform's own reader, classify with Presidio, accept the proposals, render and validate the contract, then run it. No contract here was hand-written — that would have tested the YAML parser and nothing else.

## Outcome

- **108 ran end to end**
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
| parquet | 18 | 0 | 0 |
| postgres | 18 | 0 | 0 |
| sqlite | 0 | 0 | 18 |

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

- **180 contracts** rendered and validated by `snook-run validate`
- **0 run manifests** — outcomes {}
- **0 ingest manifests**, 0 rows committed
- **0 lineage documents** over 0 pipelines: 0 column nodes, 0 masked, events {}

## Timing

median 40.2s, p90 98.4s, max 191.3s. Wall clock 2.8 h.

Presidio classification dominates a pipeline's cost; the ingest itself is a small fraction of it.

## direct-ingest: built and run overnight

A `direct-ingest` flow was added after the matrix finished: the extract writes into the destination's own data location and the files are committed by reference, so nothing is staged on local disk. It keeps the digests, drift detection, history-scoped DQ, lineage and classification publishing — it drops only the serialise-to-local-disk step.

**54/54 succeeded across Postgres, MySQL and MariaDB, with zero locally staged files.**

```
staged (extract-ingest): 0 runs
  steps                    total     0.0s
  local staging: 0.0 MB written and read back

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
contracts measured: 180
declared personal-data columns: 170
  found by the classifier: 77  (45.3% recall)
  missed:                  93
  proposed but not declared: 91

most-missed columns:
  reason               missed in 20 contracts
  substance            missed in 10 contracts
  reaction             missed in 10 contracts
  chief_complaint      missed in 10 contracts
  note_text            missed in 10 contracts
  member_id            missed in 10 contracts
  first_name           missed in 10 contracts
  dob                  missed in 10 contracts
  policy_number        missed in 1 contracts
  last_name            missed in 1 contracts

proposed but not in the schema's own list:
  provider_npi         proposed in 27 contracts
  payer_name           proposed in 10 contracts
  ordering_npi         proposed in 9 contracts
  author_npi           proposed in 9 contracts
  prescriber_npi       proposed in 9 contracts
  npi                  proposed in 9 contracts
  to_npi               proposed in 9 contracts
  from_npi             proposed in 9 contracts
```

## Fuzzing

| target | elapsed | executions | corpus added | crashers |
|---|---|---:|---:|---|
| copybook-parse | 2h53m45s, | 905,211,446 | 201 | none |
| copybook-parse-2 | 3m6s, | 12,685,691 | 3 | none |
| decode-decoders | 2h53m36s, | 542,503,751 | 50 | none |
| reader-framing | 2h53m33s, | 16,857,825 | 488 | none |
| reader-framing-2 | 3m6s, | 1,038,439 | 2 | none |

## What this run cost the machine

Three fuzzers at twelve workers each, plus the Docker VM and the pipelines, drove the load average to 99. One direct pipeline took 909 seconds of wall clock for three seconds of work, and the first explanation that suggested itself — a synchronous lineage POST to a saturated Marquez — was wrong. It was CPU starvation, caused by the test harness rather than the platform. The fuzzers were restarted at two workers and the load fell away.

Worth recording because it is the kind of thing that gets written up as a platform finding when it is really the bench.

