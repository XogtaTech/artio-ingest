# Platform demonstration: snook ingests, snooketl aggregates, Raaga orchestrates

One retail-banking estate, end to end, on one machine. Three sources, three
protected ingestions authored in the snook UI, three ETL pipelines in
snooketl, all of it registered as jobs in Raaga and run from Raaga's console.
Every number below was measured here; the evidence directory holds the
screenshots, run manifests and governance bundles that back them.

## The estate

| Source | What | Where | Rows |
|---|---|---|---|
| KYC customer profile | 50 columns: names, DOB, SSN, ID document, contact details, address, employment, KYC status, risk, branch, segment | Oracle Free (`snook-src-oracle`, schema `KYC`) | 10,000,000 |
| Card transactions | 100-field fixed-length EBCDIC (cp037) with COMP-3 amounts, described by a COBOL copybook: customer id, Luhn-valid PAN, merchant id/name/MCC/city, terminal, auth, response, amounts, flags | mainframe feed as files, day 1 and day 2 | 10,000,000 + 2,000,000 |
| Branch lookup | 60 branches over 5 regions | Postgres (`snook-src-pg`) | 60 |

Generators, DDL, loaders: `gen-customers/`, `gen-txn/`, `oracle/`, `postgres/`.
The Oracle load runs through SQL*Loader in direct path from generated CSV
chunks; the feed is written straight to EBCDIC by the generator that also
emits its copybook, so the two cannot drift.

## Ingestion (snook)

The three contracts were authored in the snook UI, in a real browser, with a
screenshot at every step (`evidence/ui/<pipeline>/`). The classifier proposed
what it could; a reviewer declared the rest by hand and accepted each
decision. `snook-run validate` ran inside the page. The contracts it wrote
are in `contracts/`.

| Pipeline | Protection declared | Destination |
|---|---|---|
| customer-profile-kyc | FIRST_NAME, MIDDLE_NAME, LAST_NAME, DOB, ADDR_LINE1 → **encrypt** under the customer's own Keyring key (erasable per person); SSN, ID_DOC_NUMBER → **fpe**; EMAIL → **pseudonymize** (joinable); PHONE_* → **mask** keep 4; POSTAL_CD → mask keep 3; CITY classified, in the clear. One job: its first run is the full load, every later run the watermark delta, and `mode=full` from Raaga a reload | `raw.customer_profile`, upsert on CUSTOMER_ID, watermark UPDATED_TS |
| card-txn | card_number → **vault-token** through Custody's batch door; customer_id classified, in the clear (the join key). One contract for the feed: its source is the landing pattern `.state/landing/card_txn_*.dat`, each run takes the oldest file the contract has not ingested, and the contract's `archive_to` moves the file out of the landing directory as the last step of a successful run. Raaga runs it on arrival: the job's schedule is a file watch, not a clock | `raw.card_txn`, direct-ingest append |
| branch-lookup | manager_email, manager_name, phone classified, in the clear | `raw.branch`, upsert on branch_code |

What a downstream reader sees of the profile (`etl/probe_customer.pipeline.json`):

```
CUSTOMER_ID,FIRST_NAME,LAST_NAME,DOB,SSN,EMAIL,PHONE_MOBILE,ADDR_LINE1,POSTAL_CD,CITY,BRANCH_CODE
1,enc:dek-qqlg89NcBdcr:HlyHq3…,enc:dek-qqlg89NcBdcr:TQ57xW…,enc:dek-qqlg89NcBdcr:FxCGOE…,947178415,psn_37d16dc33e9b1668742f,••••••0158,enc:dek-qqlg89NcBdcr:cCIXCC…,••• 5P7,Edmonton,BR056
2,enc:dek-LcJtjiBv3JrH:JzCrrx…,enc:dek-LcJtjiBv3JrH:M7XzXA…,enc:dek-LcJtjiBv3JrH:xjKT6y…,583988692,psn_23ae9d452136b8009c94,••••••8535,enc:dek-LcJtjiBv3JrH:yOAAGB…,••• 3W7,Hamilton,BR001
```

A different key per customer; the SSN keeps its shape; the pseudonym joins;
the phone keeps its last four.

### Measured

Every run was started from Raaga's console; the numbers are from the run
manifests under `.state/runs/` and the console's own run records.

| Run (from Raaga) | Rows | Values protected | Wall |
|---|---|---|---|
| ingest-customer-profile, day 1 full load | 10,000,000 | 116,667,359 — 46,667,359 encrypted through Keyring (one key per customer, minted as it went), 20,000,000 FPE, 10,000,000 pseudonymised, 40,000,000 masked | 448 s |
| ingest-customer-profile-daily, day 2 (100,000 profiles changed in Oracle) | 100,000 | 1,166,637 | 82 s |
| ingest-customer-profile-daily, day 3, nothing new | 0 | 0 | 10 s |
| ingest-card-txn-day1, full load | 10,000,000 | 10,000,000 PANs through Custody | 280 s |
| ingest-card-txn-day2, append | 2,000,000 | 2,000,000 PANs | 52 s |
| ingest-branch | 60 | 0 (classified, in the clear) | 2 s |

Keyring finished the day-1 load at 1.04 GB under a 6 GB cap, with the
memory policy from the earlier run in force; the same load had killed it
at 12 GB before that policy existed.

## Aggregation (snooketl)

`etl/` holds the pipelines and the catalog file; they read the protected
Iceberg tables through the same REST catalog snook-load wrote to.

| Pipeline | What | Target |
|---|---|---|
| customer_txn_summary | per customer: purchase count, amount, average and largest ticket; returns; declines | `gold.customer_txn_summary` (overwrite) |
| branch_performance | the feed joined to the branch lookup from Postgres, per branch and region: count, net amount, average ticket, distinct customers | `gold.branch_performance` (overwrite) |
| customer_dim_scd2 | the profile as a historized dimension: a move, a segment change or a closure closes the open version and opens a new one, effective from UPDATED_TS; day 1 reads the pinned day-1 snapshot, day 2 the changed rows | `gold.customer_dim` (scd2) |

| Pipeline (run from Raaga) | Read | Wrote | Wall |
|---|---|---|---|
| customer_txn_summary | 12,000,000 transactions | `gold.customer_txn_summary`, 6,340,550 customers (overwrite) | 61 s |
| branch_performance | 12,000,000 transactions, 60 branches (Postgres, live) | `gold.branch_performance`, 60 rows (overwrite) | 19 s |
| customer_dim_scd2, day 1 (pinned to the day-1 snapshot) | 10,000,000 profiles | `gold.customer_dim`, 10,000,000 versions opened (merge-on-read, Iceberg v2) | 123 s, snook-etl 5.0 GB peak |
| customer_dim_scd2, day 2 (`since=2026-09-02`) | 100,000 changed profiles | 93,315 versions closed and 93,315 opened; 6,685 unchanged on the tracked columns | 502 s |

`evidence/tables/` holds a rendered sample of every table, as a reader sees
it: the protected profile, the tokenised feed, both summaries, and three
customers' two versions each in the dimension.

## Orchestration (Raaga)

Raaga's Master API, scheduler, outcome consumer and one Agent run on this
machine over its Postgres bus (`raaga/up.sh`); the Agent executes each job's
command as a local process, which is what makes `localhost` mean the
services above. The jobs, their schedules and their dependencies are
registered by `raaga/register.py`; `raaga/run-job.sh` is what each job runs.
The graph also carries the estate's lifecycle: `estate-phase-N` jobs run
`estate.sh`, which starts what a phase needs and stops what it does not, and
the work of each phase depends on its estate job while the next estate job
depends on that work — so Oracle and Keyring are stopped by the DAG the
moment the last load that needs them has succeeded (`RUNBOOK.md`).
Runs were started with **Run now** in Raaga's console in a real browser
(`raaga/console.py`), and every snook-run carries a Raaga execution context
and writes a governance evidence bundle (`evidence/runs/<pipeline>/`).

Two things about Raaga shaped the day. A manual run is not an override: it
waits in the request queue until the job's dependencies have a successful
latest run, so the SCD2 day-1 build could not start until the full customer
load had itself succeeded from the console. And a job's launch spec is read
at dispatch, so a correction to it (the binary directory, below) took effect
on the waiting request without re-submitting it.

The complete run history follows, failures included, because the failures
are where the findings came from. Each failed run names its cause.

Every run of the day, in order, as Raaga recorded it (`evidence/raaga/runs.txt`;
the console screenshots are beside it):

| Job | Started | Outcome | Wall | If it failed, why |
|---|---|---|---|---|
| estate-phase-2 | 17:41:51Z | SUCCESS | 5 s | |
| ingest-customer-profile | 17:56:46Z | SUCCESS | 448 s | |
| oracle-day2-changes | 18:04:21Z | SUCCESS | 22 s | |
| ingest-customer-profile-daily | 18:04:52Z | SUCCESS | 82 s | |
| estate-phase-3 | 18:07:25Z | FAILED | 15 s | the Docker VM could not open the Desktop folder to build Custody (finding 3) |
| estate-phase-3 | 18:11:28Z | SUCCESS | 292 s | |
| ingest-card-txn-day1 | 18:19:25Z | SUCCESS | 280 s | |
| ingest-card-txn-day2 | 18:24:16Z | SUCCESS | 52 s | |
| estate-phase-4 | 18:26:38Z | SUCCESS | 7 s | |
| ingest-branch | 18:28:04Z | SUCCESS | 2 s | |
| etl-customer-txn-summary | 18:28:12Z | SUCCESS | 61 s | |
| etl-branch-performance | 18:29:19Z | SUCCESS | 19 s | |
| etl-customer-dim-scd2-day1 | 18:29:47Z | FAILED | 47 s | stack overflow building a ten-million-term key filter (finding 1) |
| etl-customer-dim-scd2-day1 | 19:00:42Z | SUCCESS | 123 s | |
| etl-customer-dim-scd2-day2 | 19:02:46Z | SUCCESS | 502 s | |
| estate-phase-2 | 19:14:41Z | SUCCESS | 1,211 s | the work took a minute; the job's shell lingered as the restarted API's parent (finding 4) |
| ingest-customer-profile-daily | 19:34:58Z | SUCCESS | 10 s | day 3: nothing past the watermark |
| estate-phase-5 | 19:35:17Z | SUCCESS | 7 s | |

## What the run found, and what changed because of it

This is the second complete run. The first (kept in git history) found the
Keyring memory policy, the parameter expansion, the snapshot pin, the
bounded decode sample, the Oracle watermark literal and the zero-row day.
Running it again from nothing, with the estate in phases and Raaga carrying
the lifecycle, found these:

1. **A ten-million-key merge overflowed the stack** (`snooketl` 7a2a11e).
   The SCD2 day-1 build chained the batch's keys with OR one row at a time,
   and iceberg-go's expression visitor recurses per term. A single-column
   key is now one IN over the distinct values, a composite key a balanced
   tree, and a table with no snapshot is not scanned at all. Day 1 then
   built 10,000,000 versions in 123 s.
2. **Unquoted placeholders failed at planning** (`snooketl` a6fc2a3).
   `CUSTOMER_ID IN (${ids})` was compiled before parameters were expanded.
   Expansion now runs first, on a copy of the document.
3. **The Docker VM lost the Desktop folder.** macOS privacy denied the
   Virtualization VM the Desktop folder mid-day; Custody's environment,
   which bind-mounts its repository to build its shard tools, could not
   start. `estate.sh` detects a repository the VM cannot open and builds
   from a worktree of the same commit under `~/.snook/src`. The lasting fix
   is a click in System Settings, and the guide says so.
4. **A daemon started from a job kept the job open.** `cd … && nohup cmd &`
   backgrounds the whole list, so a forked copy of the estate script
   survived as the daemon's parent and held the Agent's output pipe: the
   phase-2 transition showed RUNNING for twenty minutes after it finished.
   Daemons are now started as `( cd …; exec nohup cmd ) &` with their
   descriptors on files.
5. **An invalid OpenLineage producer** (`snook` dd5cdb2). The Raaga
   context's `component_version` was written into the producer URI verbatim
   and had spaces in it; Marquez answered 500 and the customer runs' lineage
   was lost until a later run re-emitted it. snook-run now refuses such a
   context at load, naming the field.
6. **Raaga's Master could not be installed** (`raaga` 4b6bc86): a hard
   dependency on a package no index served. The bundle parser falls back to
   an in-repo implementation; the package is an extra.
7. **A feed is an event, not two contracts** (`snook` 6f4f1e3, 448b178; `raaga` d11e993, 6c6701b, e5f59bb, 046776b). The first run had a
   contract per day of the card feed and a Run now per day. Now a file
   source names a landing pattern, each run takes the oldest file the
   contract's ledger does not hold, and the contract's `archive_to` moves it
   out of the landing directory when the run succeeds. Raaga's schedule for
   the job is a file watch: the Agent holds the dispatched job until a new
   file has landed and sat still, runs it with the file in
   `RAAGA_WATCH_FILES`, and keeps one watcher per job. Getting there found
   four things in Raaga: the watch fired on "a file exists" and told the job
   nothing; a held dispatch was re-checked only when its bus lease expired
   (five minutes); `max_concurrent` had never counted anything, because the
   Master never populated running jobs; and marking a watcher RUNNING made
   it the job's latest outcome and stalled its dependents, which is why the
   Master now tracks in-flight dispatches separately and a watcher is
   silent. Custody's dev-mode Vault, stopped and started by the estate, came
   back empty; its test environment now keeps its keys and reseeds
   (`snook-custody` 05183c7).
8. **A table load is one job with a mode** (`raaga` 046776b, `snook`
   448b178). Run now takes parameters; `mode=full` reloads, anything else
   continues from the watermark, and the first run is the full load because
   there is nothing to continue from.
9. **snooketl was invisible in Grafana** (`snooketl` 72f8a92). snook-run
   pushed its runs to the Pushgateway and snooketl pushed nothing, so the
   day's aggregation had no dashboard. Each run now pushes last-run gauges
   (outcome, duration, rows read and written, what a merge did), and the
   `snooketl pipelines` dashboard reads them; `snook-etl metrics` replays a
   manifest for a gateway that was away.
10. **Host memory is the ceiling now, not the VM.** snook-etl peaked at
   5.0 GB building the dimension; the authoring API (a 1 GB classifier
   model) and a headless browser were killed under the pressure. The phases
   keep the VM under 7 GB; the host side of phase 4 deserves the same care.

## Reproducing

    ./oracle/load.sh 10000000              # the profile table
    (cd .. && go run ./deploy/platform-demo/gen-txn -rows 10000000 -day 1 ...)
    ./postgres/branches.sql                # via psql into snook-src-pg
    . ./env.sh                             # secrets in .state/, never here
    python3 ui/journey.py ui/<pipeline>.json evidence/ui/<pipeline> contracts/<pipeline>.yaml
    SNOOK_BIN=<dir holding snook-run and snook-etl> python3 raaga/register.py
    ./raaga/up.sh                          # Master API, scheduler, outcome consumer, one Agent
    python3 raaga/console.py evidence/raaga <job id>
