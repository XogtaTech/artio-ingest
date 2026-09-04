# The platform, end to end, on one machine — a step-by-step guide

This is the walk-through of one complete run: three sources, three
protected ingestions authored in snook's UI, three snooketl pipelines, all of
it registered in Raaga and started from Raaga's console, with metrics in
Grafana and column lineage in Marquez. Every step names the command that was
run, what to expect, and the screenshot taken at that moment. The
screenshots are in `evidence/`; nothing in this guide was staged.

The machine is a 24 GB Mac with a 16 GB Docker VM. The estate is brought up
in phases (`RUNBOOK.md`), and each phase stops what the next does not need.
Only the products' own tooling and Docker are used: snook, snooketl,
Custody, Keyring and Raaga from their repositories, their test environments
for the databases they need, and this directory's scripts, which are part
of the demo and committed with it.

---

## 0. Before anything: the tooling

    cd snook && for m in snook-run snook-extract snook-load snook-decode snook-tokstage snook-ship snook-dq; do (cd $m && go build -o ~/.snook/bin/$m ./cmd/$m); done
    cd snooketl && go build -o ~/.snook/bin/snook-etl ./cmd/snook-etl
    cd snook/snook-api && python3 -m venv .venv && .venv/bin/pip install -r requirements.txt playwright && .venv/bin/python -m spacy download en_core_web_lg && .venv/bin/playwright install chromium
    cd raaga && python3 -m venv .venv && .venv/bin/pip install -e .
    cd keyring && docker build -f deploy/Dockerfile -t keyring/keyvaultd .

Binaries live in `~/.snook/bin`, which is where every job started by Raaga
looks for them. The Python environments live inside their repositories.
Raaga's install needed one product change: the Master no longer requires the
external governance-bindings package to start (`raaga` 4b6bc86).

## 1. Phase 2: the estate for the customer profile

    ./estate.sh 2

Brings up Raaga (its Postgres, Master API, scheduler, outcome consumer, one
Agent, and the console on :5174), the lake (MinIO and the Iceberg REST
catalog), observability (Prometheus, Pushgateway, Grafana, Tempo, the OTel
collector), Marquez for lineage, snook's authoring plane (the API on :8081
with the classifier, the UI on :5173), Oracle, and Keyring (a primary with a
synchronous standby, and keyvaultd capped at 6 GB). Custody and the branch
Postgres are not started: nothing in this phase uses them.

`evidence/estate/phase-2.txt` is what `./estate.sh status` printed: every
container and what it costs. The whole phase idles at 2.3 GB in the VM
before Oracle holds any data.

## 2. The 10,000,000-row customer profile in Oracle

    ./oracle/load.sh 10000000

The generator writes 50-column rows — names, DOB, SSN, ID document, three
phone numbers, email, address, employment, KYC status and risk, branch
code, segment — in chunks of a million, and SQL*Loader takes each chunk in
direct path. The `kyc` user and its password are created by the script; the
DSN is written to `oracle/.state/kyc-dsn.env` (mode 600), which `env.sh`
exports as `KYC_DSN`. Nothing secret is in this guide or the repository.

`evidence/estate/oracle-load.txt`: ten chunks, 146 s, 10,000,000 rows.

## 3. Registering the jobs in Raaga

    SNOOK_BIN=$HOME/.snook/bin ../../../raaga/.venv/bin/python raaga/register.py

One environment (`platform-demo`, served by the Agent on this machine) and
fifteen jobs: the eleven that do the work and four `estate-phase-N` jobs
that move the estate between phases, wired so that each phase's work depends
on its estate job and the next estate job depends on that work. Run now on
any job waits until its dependencies' latest runs are SUCCESS.

![Raaga: the fifteen registered jobs](evidence/raaga/raaga-02-jobs.png)

The first job run from the console is `estate-phase-2` itself — a no-op
here, since the estate is already at phase 2, but it is what the customer
load depends on, and it is how a fresh machine would begin.

![Raaga: Run now on estate-phase-2](evidence/raaga/raaga-05-run-now-estate-phase-2.png)
![Raaga: the run reaches SUCCESS](evidence/raaga/raaga-06-runs-estate-phase-2-success.png)

## 4. Authoring the customer profile contract in the UI

    ../../snook-api/.venv/bin/python ui/journey.py ui/customer-profile-kyc.json evidence/ui/customer-profile-kyc contracts/customer-profile-kyc.yaml

`ui/journey.py` drives a real browser through the authoring UI, taking a
screenshot at every step; `ui/customer-profile-kyc.json` holds the choices
a reviewer would make. The contract at the end is written by the API, not by
the script.

**4.1 New pipeline.** The Pipelines page; a new pipeline named
`customer-profile-kyc`.

![Pipelines](evidence/ui/customer-profile-kyc/01-pipelines.png)

**4.2 A connection, by reference.** The Sources page's *New connection*
form: name `oracle-kyc`, engine `oracle`, and the DSN named by its
environment variable `KYC_DSN`. The DSN itself never enters the page.

![New connection](evidence/ui/customer-profile-kyc/02-new-connection.png)
![Connection saved, credential resolved](evidence/ui/customer-profile-kyc/03-connection-saved.png)

**4.3 The source.** The connection is used and the table
`KYC.CUSTOMER_PROFILE` chosen from those the API lists.

![Source](evidence/ui/customer-profile-kyc/04-source.png)

**4.4 Read schema.** The API reads a sample of 200 rows and the 50 fields
with their types. This sample is all the classifier ever sees; the load
reads every row.

![Schema read](evidence/ui/customer-profile-kyc/05-schema-read.png)

**4.5 Classify.** Nineteen recognisers across the jurisdictions selected
propose what they can — names, SSN, phones, email, ID document, location —
and say how confident they are. Proposals only: nothing is accepted until a
person accepts it.

![Classified](evidence/ui/customer-profile-kyc/06-classified.png)

**4.6 Decisions.** The reviewer's decisions, column by column. Names, DOB and
the address line: **encrypt** under the customer's own Keyring key (subject
`customer`, the `CUSTOMER_ID` column), deterministic so the same value
encrypts the same way for one person. SSN and ID document: **FPE**, so the
shape survives. Email: **pseudonymize**, joinable. Phones: **mask** keeping
the last four; postal code keeping three. City: classified and left in the
clear. Columns the classifier had no view on are declared by hand
(`classify by hand`).

![Decisions](evidence/ui/customer-profile-kyc/07-decisions.png)

**4.7 Destination.** The catalog `minio-lake` (registered with the API by
name, its properties in an environment variable), namespace `raw`, a new
table `raw.customer_profile` to be created on first load, flow
`extract-ingest`, load mode `upsert` on `CUSTOMER_ID`, watermark
`UPDATED_TS` for the daily incremental.

![Destination](evidence/ui/customer-profile-kyc/08-destination-namespace.png)

**4.8 The contract.** The YAML the page composed from the decisions:
50 fields, the protection block, the destination.

![Contract](evidence/ui/customer-profile-kyc/09-contract.png)

**4.9 Validate and save.** `snook-run validate` runs inside the page against
the same binary the jobs use, and the contract is written to
`contracts/customer-profile-kyc.yaml` only if it validates.

![Validated](evidence/ui/customer-profile-kyc/10-validated.png)

## 5. The customer profile, loaded from Raaga's console

    ../../snook-api/.venv/bin/python raaga/console.py evidence/raaga ingest-customer-profile oracle-day2-changes ingest-customer-profile

`raaga/console.py` opens Raaga's console in a real browser, sets the project
and operator, clicks **Run now** on each job in turn, waits for the run to
reach a terminal state, and photographs the Runs page. One job for the
table, run twice, with a source job between:

**5.1 The first run is the full load.** `ingest-customer-profile` runs
`snook-run` on the contract with `-incremental`; there is no previous run
to continue from, so this run is the full table: snook-extract reads every
row from Oracle, protects each value as the contract says (46,667,359 of
them through Keyring, which mints one key per customer as it goes), writes
Parquet, and snook-load merges it into `raw.customer_profile` — created on
this first run. (This walk-through's first pass had a second job for the
daily delta; a table load is one job whose mode is the operator's to set.)

![Run now: ingest-customer-profile](evidence/raaga/raaga-05-run-now-ingest-customer-profile.png)
![SUCCESS](evidence/raaga/raaga-06-runs-ingest-customer-profile-success.png)

| | |
|---|---|
| Rows | 10,000,000 |
| Values protected | 116,667,359 — 46,667,359 encrypted (five columns, one key per customer), 20,000,000 FPE, 10,000,000 pseudonymised, 40,000,000 masked |
| Wall | 448 s, of which the Iceberg merge 33 files |
| Keyring at the end | 1.04 GB, under a 6 GB cap |

**5.2 Day 2 arrives in Oracle.** `oracle-day2-changes` applies the day's
changes to 100,000 profiles — moves, segment changes, closures — with
`UPDATED_TS = 2026-09-02`. A source job in the same graph, so the incremental
that follows depends on it.

![Run now: oracle-day2-changes](evidence/raaga/raaga-07-run-now-oracle-day2-changes.png)
![SUCCESS](evidence/raaga/raaga-08-runs-oracle-day2-changes-success.png)

**5.3 The same job, the next day.** `ingest-customer-profile` again: this
time there is a previous run, so snook-extract reads only rows past the
watermark it recorded, protects them the same way (the same customer gets
the same key, so the same name encrypts the same way), and snook-load
merges 100,000 keys by predicate. Run now with the parameter `mode=full`
would have reloaded the table instead — the job's mode is a run parameter,
typed into the field beside Run now, and reaches the job as
`RAAGA_PARAM_MODE`.

![Run now: ingest-customer-profile-daily](evidence/raaga/raaga-09-run-now-ingest-customer-profile-daily.png)
![SUCCESS](evidence/raaga/raaga-10-runs-ingest-customer-profile-daily-success.png)

| | |
|---|---|
| Rows | 100,000 |
| Values protected | 1,166,637 |
| Wall | 82 s |

**5.4 The same event for a table.** A control file is not a file-feed
notion. The profile job's schedule watches `customer_profile_*.ctl` in the
same landing directory; when operations write one — the business date, the
mode, a note — the job runs with those as its parameters, `mode` deciding
between the watermark delta and a reload exactly as the console's field
does. The day-4 close was released this way:

```json
{ "business_date": "2026-09-04", "mode": "incremental", "sender": "kyc-operations",
  "note": "day-4 close: nothing changed since 2026-09-02" }
```

![Runs: the profile job released by its control file](evidence/raaga/runs-customer-marker-success.png)

A table contract has no archive, so what becomes of its control file is
Raaga's business, not the job's: when the run it released succeeds, the
Agent renames the marker to `<name>.used` where it landed. The landing
folder is then its own record of what was taken, the used marker no longer
matches the watch, and an Agent restart does not treat it as an arrival. A
failed run leaves its marker untouched, so the operator sees what was not
taken and a restart releases it again. The day-5 close, sent after the
estate came back for it:

```json
{ "business_date": "2026-09-05", "mode": "incremental", "sender": "kyc-operations",
  "note": "day-5 close" }
```

![Runs: the profile job released by its control file, the marker marked used](evidence/raaga/runs-customer-marker-used.png)

The landing folder afterwards:

```
customer_profile_2026-09-04.ctl.used
customer_profile_2026-09-05.ctl.used
```

The card feed never shows a `.used` file: its contract archives the data
and the marker together at the end of the run, and the Agent finds nothing
left to rename. Which of the two happens is the contract's choice.

**5.5 What a reader sees.** A snooketl probe of the landed table
(`etl/probe_customer.pipeline.json`), rendered:

![raw.customer_profile, as landed](evidence/tables/table-raw.customer_profile.png)

A different key per customer (`enc:dek-…:`), the SSN with its shape, the
pseudonym, the phone keeping its last four, the city in the clear.

## 6. Phase 3: the estate for the card feed

    (from the console) Run now → estate-phase-3

The job runs `estate.sh 3`: it **stops Oracle and Keyring** — nothing in
this phase needs them — and starts Custody: Vault, a replicated Postgres,
the gateway, vaultsvc, tokenize and hmac services on their segmented
networks, and the batch door forwarded to the host. `evidence/estate/phase-3.txt`
shows the result: eight `tok-*` containers, Oracle and Keyring exited, the
VM at 2.3 GB.

![Run now: estate-phase-3](evidence/raaga/raaga-05-run-now-estate-phase-3.png)
![SUCCESS](evidence/raaga/raaga-06-runs-estate-phase-3-success.png)

The first attempt failed (`raaga-06-runs-estate-phase-3-failed.png`), and
the failure is part of the record: Custody's test environment bind-mounts
its repository to build its shard tools, and the Docker VM on this machine
had lost the macOS permission to open the Desktop folder. `estate.sh` now
detects that and builds from a worktree of the same commit under
`~/.snook/src`; the permanent fix is to grant the Virtualization VM access
to the Desktop folder in System Settings → Privacy & Security.

## 7. Authoring the card feed contract in the UI — one contract, a landing pattern

    cp .state/data/card_txn_2026-09-01.dat .state/landing/      # so Read schema has a file to sample
    ../../snook-api/.venv/bin/python ui/journey.py ui/card-txn.json evidence/ui/card-txn contracts/card-txn.yaml

The feed is a mainframe file: 100 fixed-length EBCDIC (cp037) fields per
618-byte record, COMP-3 amounts, described by the COBOL copybook the
generator wrote next to it. A daily feed is one contract and many files, so
the source is not a file but where files land: the pattern
`.state/landing/card_txn_*.dat`. Each run takes the oldest file matching it
that the contract has not ingested — the contract keeps a ledger in its run
state, the way a table source keeps a watermark — and a run that finds
nothing new is an empty success. The first version of this demo had a
contract per day, which is the smell the pattern removes (`snook` 6f4f1e3).

**7.1 Source.** Kind `copybook`, the landing pattern, the copybook, code
page `cp037`. The API samples the oldest file the pattern matches.

![Source](evidence/ui/card-txn/02-source.png)

**7.2 Read schema.** snook-decode reads a bounded sample from the 6 GB file
— the record length from the copybook tells it exactly how many bytes a
sample of 200 records is — and the 100 fields appear with their types.

![Schema read](evidence/ui/card-txn/03-schema-read.png)

**7.3 Classify and decide.** The classifier finds the PAN. Decision:
`card_number` → **vault-token** through Custody's batch door, so what lands
is a token that round-trips only inside the CDE; `customer_id` classified
and left in the clear, because it is the join key to the profile.

![Classified](evidence/ui/card-txn/04-classified.png)
![Decisions](evidence/ui/card-txn/05-decisions.png)

**7.4 Destination and contract.** `raw.card_txn`, flow `direct-ingest`
(file → lake, no database), load mode `append`, files landing under
`s3://warehouse/landed/card_txn` before the commit.

![Destination](evidence/ui/card-txn/06-destination-namespace.png)
![Contract](evidence/ui/card-txn/07-contract.png)
![Validated](evidence/ui/card-txn/08-validated.png)

## 8. The card feed: a file lands, Raaga runs the contract

No Run now for this one. The job's schedule has no clock; it names a
**file watch** on the landing directory, and Raaga's Agent holds the
dispatched job until a file matching `card_txn_*.dat` has landed and sat
still for five seconds, then runs it with the file named in
`RAAGA_WATCH_FILES`. A second file is a second arrival and a second run;
the contract's ledger is what makes sure a file is never taken twice. The
Master dispatches one watcher at a time (`max_concurrent 1`), a watcher
that sees nothing for ten minutes ends SKIPPED and is replaced, and the
files a run has ingested are moved out of the landing directory by a
separate job, `archive-card-feed`, once the run has succeeded.

![Jobs: ingest-card-txn is a file watch, archive-card-feed depends on it](evidence/raaga/jobs-with-file-watch.png)

**8.1 Day 1 lands.** The day-1 file is already in the landing directory
when the job is enabled; the Agent treats what is present at the first
watch as an arrival, so nothing that landed before the watch began is
lost. The run starts within seconds. Its log opens with what Raaga released
it for: `raaga file watch: …/card_txn_2026-09-01.dat`.

![Runs: the watch-released run in flight](evidence/raaga/runs-card-watch-released-day1.png)
![Runs: day 1 SUCCESS](evidence/raaga/runs-card-watch-day1-success.png)

**8.2 Day 2 lands.**

    cp .state/data/card_txn_2026-09-02.dat .state/landing/

Nothing else. The next watcher, dispatched when day 1's run ended, sees a
file it has not run for, and runs.

![Runs: day 2 released by its arrival](evidence/raaga/runs-card-watch-day2-success.png)

| Run | Released by | Records | PANs tokenised | Wall |
|---|---|---|---|---|
| day 1 | `card_txn_2026-09-01.dat` | 10,000,000 | 10,000,000 | 285 s |
| day 2 | `card_txn_2026-09-02.dat` | 2,000,000 | 2,000,000 | 51 s |
| day 3 | `card_txn_2026-09-03.dat` | 500,000 | 500,000 | 11 s (with the move to the archive) |

**8.3 The control file.** In practice a feed is not just a data file: the
sender writes the data, then a marker — `.ctl`, `.done`, `.json` — whose
arrival means *complete, run*, and the marker is where the sender says
what it sent. From day 5 the watch is on the marker, not the data
(`file_pattern: card_txn_*.ctl`, `marker: json`). When it lands, Raaga's
Agent reads it: every top-level field becomes a run parameter
(`RAAGA_PARAM_DATA_FILE`, `RAAGA_PARAM_BUSINESS_DATE`, `RAAGA_PARAM_RECORDS`,
`RAAGA_PARAM_SHA256`, …) and its path is `RAAGA_MARKER_FILE`. snook-run
reads the same file: the `data_file` it names is the run's source, the
`sha256` is checked before a byte is decoded, the `records` count is
checked against the extract — a marker that promises 500,000 over a file
holding fewer is a failed run, not a warning — and the marker is archived
with the data it described.

    ./.state/gen-txn -rows 500000 -day 5 -data .state/data/card_txn_2026-09-05.dat -copybook .state/data/card_txn.cpy -marker .state/data/card_txn_2026-09-05.ctl
    cp .state/data/card_txn_2026-09-05.dat .state/landing/      # the data lands first
    cp .state/data/card_txn_2026-09-05.ctl .state/landing/      # then the marker: this is the event

```json
{
  "business_date": "2026-09-05",
  "complete": true,
  "data_file": "card_txn_2026-09-05.dat",
  "records": 500000,
  "sender": "cards-mainframe",
  "sha256": "…"
}
```

![Runs: day 5 released by its control file](evidence/raaga/runs-card-marker-day5-success.png)

| Run | Released by | Verified against the marker | Records | Wall |
|---|---|---|---|---|
| day 5 | `card_txn_2026-09-05.ctl` | sha256 of the data file, 500,000 records | 500,000 | 16 s |

The run's log opens with the event as the job saw it:
`raaga control file: …/card_txn_2026-09-05.ctl` and its parameters, then
snook-run's `control file` line naming the data file and the business date,
and ends with both files moved to the archive.

The marker names the data file, so the run does not depend on the landing
folder being tidy: it takes exactly the file the sender named, whether or
not earlier days are still lying there. Archiving is therefore a choice the
contract makes (`archive_to`), not something the trigger needs. The customer
profile job shows the other shape: a marker with no data file and no
archive, left in place after the run.

**8.4 Reconciliation: what the marker may promise.** Every field beyond
the file name is optional; each one the sender gives is a check the run
must pass, and every check is on the run manifest under `reconciliation`
with what was expected and what was found, whether the run went on or not.

| Field | Checked | When |
|---|---|---|
| `records` (or `record_count`) | rows the extract read | after the extract, for a file or a table |
| `bytes` (or `size`) | the data file's length | before a byte is decoded |
| `sha256`, `md5`, `sha1`, `crc32` | a digest of the data file, hex | before decoding, all in one read |
| `checksum` + `algorithm` | the same, for senders that name the algorithm | before decoding |

Day 6 was sent with a size, a sha256 and a count, and all three held:

```
run 23:40:02Z  outcome succeeded  source card_txn_2026-09-06.dat
bytes    expected 309000000                                                        actual 309000000                                                        ok
sha256   expected af86cfb083dcd9c07a3483b9f00c871cd7a60e28698bd4ff4fc2bd7a3e2aea3f actual af86cfb083dcd9c07a3483b9f00c871cd7a60e28698bd4ff4fc2bd7a3e2aea3f ok
records  expected 500000                                                           actual 500000                                                           ok
reconciliation ok: True   archived: card_txn_2026-09-06.dat
```

Day 7 was sent with a count one short of the file, the way a feed that
lost a record on the way out looks. The digest held, the count did not, and
the run failed before anything was loaded, with the reconciliation on the
manifest of the failed run:

```
run 23:40:45Z  outcome failed  source card_txn_2026-09-07.dat
bytes    expected 309000000                                                        actual 309000000                                                        ok
sha256   expected f408e5f4e8dcd6a909114adc433328f42d3352cd0aec4c2ec0c562351d0e7ad0 actual f408e5f4e8dcd6a909114adc433328f42d3352cd0aec4c2ec0c562351d0e7ad0 ok
records  expected 499999                                                           actual 500000                                                           MISMATCH
reconciliation ok: False   archived: (nothing: a failed run leaves the files where they landed)
```

A failed run archives nothing and the Agent renames nothing, so day 7's
data and marker stayed in the landing folder for the operator, who moved
them to `archive/rejected/` and raised it with the sender. The log line
that named the fault:

```
run failed: marker card_txn_2026-09-07.ctl says 499999 records; the extract read 500000
```

![Runs: day 6 reconciled, day 7 refused](evidence/raaga/runs-card-reconciliation.png)

A table load reconciles the same way. The day-6 profile close said the KYC
system had changed no profiles (`"records": 0`), and the delta agreed:

```
run 23:44:50Z  outcome succeeded  note: 
records  expected 0        actual 0        ok
reconciliation ok: True   marker afterwards: customer_profile_2026-09-06.ctl.used
```

Day 4, the first day tried this way, is on the record as two runs: the
watcher the Agent was already holding predated the schedule change and
still carried the old `card_txn_*.dat` pattern, so it fired on the data
file and ingested it without a marker; the new `.ctl` watcher then fired on
the marker and failed, correctly, because the data file it named had been
archived. A dispatch carries its schedule's details from the moment it was
dispatched; a schedule change reaches the next watcher, not the one in
hand.

**8.5 Archive, by the contract.** Where a file goes once ingested is part
of the contract — the *Archive to* field on the Sources page, `archive_to`
in the YAML — and moving it is the last step of a successful run, after the
ingest has committed and the ledger is written. The first pass of this
walk-through had a separate archive job, and it never ran: it depended on
the feed job's SUCCESS, and a watcher for the next file kept the job in
flight. The ledger keeps both the path the run's manifests name and where
the file went.

**8.6 The effective date rides in the same file.** A feed that arrives at
00:12 is still yesterday's business, and the day a load is *for* is not
the day it ran. The control file says which: `business_date` (or
`effective_date`, or `as_of`) is what `${run.business_date}` resolves to
in a contract's computed columns, so a column added as
`BUSINESS_DATE: ${run.business_date}` or an SCD2 `effective_from` fed from
it carries the sender's day, not the clock's. Without a control file the
operator's `-business-date` (Raaga's `RAAGA_PARAM_BUSINESS_DATE`, or
`RAAGA_PARAM_EFFECTIVE_DATE`) is used, and without either the run's own
date. The manifest records the date and where it came from. The day-7
profile close, sent as `"effective_date": "2026-09-07"`:

```
run 23:47:47Z  outcome succeeded
business_date 2026-09-07   business_date_source: control file
marker: {"business_date": "2026-09-07", "records": 0}
```

The card contract now carries the day as a column of its own. Two lines
in the contract (`schema.added` and additive schema evolution, so the
existing table gains the column rather than refusing it):

```yaml
schema:
  added:
  - name: business_date
    type: date
    value: ${run.business_date}
destination:
  schema_evolution: add
```

Day 8 landed with its control file saying `"business_date": "2026-09-08"`,
and the landed table reads it back on every row of that day (the earlier
days are null there, the column not having existed). The probe that
rendered it filters on the same date through snook-etl's built-in:

![raw.card_txn with business_date](evidence/tables/table-raw.card_txn-business-date.png)

```
run 00:01:46Z  outcome succeeded  source card_txn_2026-09-08.dat
business_date 2026-09-08   business_date_source: control file
reconciliation ok: True   archived: card_txn_2026-09-08.dat
snook-load: added to raw.card_txn: business_date
```

A table source can use the same reference in its query, so an extract
"for the day" reads the day the control file said:
`where txn_date = date '${run.business_date}'`.

Every run reports the day outward, whether or not the contract used it.
In lineage the run's nominal window is the business day, midnight to
midnight, rather than the clock, so Marquez lists a feed read at 00:12 under
the day it was for; the Raaga evidence bundle carries `business_date` at the
top. Day 9, read from Marquez after its run:

```
run 00:07:47Z  outcome succeeded  business_date 2026-09-09 (control file)
Marquez GET /api/v1/jobs/runs/02f0c24d-3090-4d0b-add4-f83a6940d5e6/facets?type=run
  nominalTime: 2026-09-09T00:00:00Z -> 2026-09-10T00:00:00Z   (the run itself ran 00:07:47Z to 00:08:01Z on the 4th)
evidence/runs/card-txn/raaga-evidence.json: "business_date": "2026-09-09"
```

snook-etl does not carry the date itself: it is an ingestion fact. A
pipeline that wants the day declares an ordinary parameter, and Raaga's
`run-job.sh` hands every `RAAGA_PARAM_*` over as `--param`, so the day the
control file named reaches the pipeline unchanged. The probe above declares
`business_date` and filters `business_date = '${business_date}'`; run with
`RAAGA_PARAM_BUSINESS_DATE=2026-09-08` it read five rows, not the table:

```
snook-etl parameters: --param business_date=2026-09-08
status: succeeded   rowsRead: {"df": 5}
```

**8.7 Day 3 lands, and is archived.** A 500,000-record day-3 file dropped
into the landing directory: the watch releases the run, the run ingests it,
and the run's last line is the move.

![Runs: day 3 released by its arrival, archived by its run](evidence/raaga/runs-card-watch-day3-success.png)

The two earlier days' files, ingested before the contract named an
archive, were moved with the one-off `snook-run archive`.

**What a reader sees** (`etl/probe_card_txn.pipeline.json`): the card
number is a 16-hex-character token that resolves only inside the CDE; the
customer id, amounts and merchant details are as the feed carried them.

![raw.card_txn, as landed](evidence/tables/table-raw.card_txn.png)

What it took to get here is in the README's findings: the Agent's watch
fired on "a file exists" rather than on an arrival and told the job
nothing; a not-ready dispatch was re-checked only when its bus lease
expired; `max_concurrent` had never counted anything; and Custody's
dev-mode Vault forgot its keys on a restart.

## 9. Phase 4: the estate for aggregation

    (from the console) Run now → estate-phase-4

`estate.sh 4`: **Custody is stopped** — the feed is in the lake and nothing
downstream calls the batch door — and the branch Postgres is started. It is
the lightest phase in the VM (`evidence/estate/phase-4.txt`), which is
deliberate: snook-etl is the largest host process of the day and runs here.

![Run now: estate-phase-4](evidence/raaga/raaga-05-run-now-estate-phase-4.png)
![SUCCESS](evidence/raaga/raaga-06-runs-estate-phase-4-success.png)

    docker exec -i snook-src-pg psql -U snook -d sourcedb < postgres/branches.sql

Sixty branches over five regions, with a manager name and email and a
branch phone — the lookup the branch performance pipeline joins to.

## 10. Authoring the branch lookup contract in the UI

    ../../snook-api/.venv/bin/python ui/journey.py ui/branch-lookup.json evidence/ui/branch-lookup contracts/branch-lookup.yaml

The same journey as the profile, against Postgres: a connection by
reference (`BRANCH_DSN`), the `branch` table, 14 fields. The classifier
finds the manager's name and email and the phone; the reviewer accepts them
as classified and leaves them in the clear — a branch directory is not a
person's record — which the contract records as a decision, not an omission.

![New connection](evidence/ui/branch-lookup/02-new-connection.png)
![Source](evidence/ui/branch-lookup/04-source.png)
![Schema read](evidence/ui/branch-lookup/05-schema-read.png)
![Decisions](evidence/ui/branch-lookup/07-decisions.png)
![Destination](evidence/ui/branch-lookup/08-destination-namespace.png)
![Validated](evidence/ui/branch-lookup/10-validated.png)

Destination `raw.branch`, upsert on `branch_code`.

## 11. Aggregation, from Raaga's console

    ../../snook-api/.venv/bin/python raaga/console.py evidence/raaga ingest-branch etl-customer-txn-summary etl-branch-performance etl-customer-dim-scd2-day1 etl-customer-dim-scd2-day2

**11.1 The branch lookup lands.** `ingest-branch`: 60 rows, upsert into
`raw.branch`, two seconds.

![Run now: ingest-branch](evidence/raaga/raaga-05-run-now-ingest-branch.png)
![SUCCESS](evidence/raaga/raaga-06-runs-ingest-branch-success.png)

**11.2 Customer transaction summary.** `etl-customer-txn-summary` runs
snooketl on `etl/customer_txn_summary.pipeline.json`: the 12,000,000-row
feed read from Iceberg through the same REST catalog snook-load wrote to,
three pass-through aggregations grouped by customer (purchases, returns,
declines), left-joined into one row per customer.

![Run now: etl-customer-txn-summary](evidence/raaga/raaga-07-run-now-etl-customer-txn-summary.png)
![SUCCESS](evidence/raaga/raaga-08-runs-etl-customer-txn-summary-success.png)

| | |
|---|---|
| Read | 12,000,000 transactions |
| Wrote | `gold.customer_txn_summary`, 6,340,550 customers (overwrite) |
| Wall | 59 s |

![gold.customer_txn_summary](evidence/tables/table-gold.customer_txn_summary.png)

**11.3 Branch performance.** `etl-branch-performance` joins the feed to the
branch lookup read live from Postgres, and groups by branch, region and
type: transaction count, net amount, average ticket, distinct customers.

![Run now: etl-branch-performance](evidence/raaga/raaga-09-run-now-etl-branch-performance.png)
![SUCCESS](evidence/raaga/raaga-10-runs-etl-branch-performance-success.png)

| | |
|---|---|
| Read | 12,000,000 transactions, 60 branches |
| Wrote | `gold.branch_performance`, 60 rows (overwrite) |
| Wall | 19 s |

![gold.branch_performance](evidence/tables/table-gold.branch_performance.png)

**11.4 The customer dimension, day 1.** `etl-customer-dim-scd2-day1` builds
`gold.customer_dim` from the profile *as it stood after the day-1 load* —
the source is pinned to that Iceberg snapshot (`snapshotId: @first-append`,
resolved by `run-job.sh` at run time) — so the history is right however
many daily merges have landed since. Every profile opens a version,
effective from its `UPDATED_TS`, current, with no end.

![Run now: etl-customer-dim-scd2-day1](evidence/raaga/raaga-05-run-now-etl-customer-dim-scd2-day1.png)
![The Runs page at the end of the day: both dimension builds SUCCESS](evidence/raaga/raaga-05-runs.png)

| | |
|---|---|
| Read | 10,000,000 (pinned snapshot) |
| Wrote | 10,000,000 versions, merge-on-read, Iceberg v2 |
| Wall | 121 s; snook-etl peaked at 5.0 GB on the host |

The first attempt crashed (`raaga-12-runs-etl-customer-dim-scd2-day1-failed.png`):
a stack overflow in iceberg-go's expression visitor, because the merge
chained ten million key terms with OR and the visitor recurses per term.
Fixed in `snooketl` 7a2a11e — one IN for a single-column key, a balanced
tree for composite keys, and no scan at all of a table with no snapshot.

**11.5 The customer dimension, day 2.** `etl-customer-dim-scd2-day2` reads
the current table with `since=2026-09-02`: the 100,000 profiles the daily
incremental merged. For each, the open version is compared on the tracked
columns; where they differ the old version is closed at the new
`UPDATED_TS` and a new one opened; where nothing tracked changed, nothing
is written.

![Run now: etl-customer-dim-scd2-day2](evidence/raaga/raaga-13-run-now-etl-customer-dim-scd2-day2.png)

The console browser that started this pair was killed by host memory pressure while snook-etl held 5 GB, after it had clicked Run now on both; Raaga queued day 2 behind day 1 and ran it when day 1 succeeded. The record is the Runs page above and `evidence/raaga/runs.txt`.

| | |
|---|---|
| Read | 100,000 |
| Closed | 93,315 versions; 6,685 unchanged on the tracked columns |
| Opened | 93,315 versions (186,630 rows written, one delete file) |
| Wall | 501 s |

![gold.customer_dim: both versions of three customers](evidence/tables/table-gold.customer_dim.versions.png)

## 12. A reload on request, and the estate for evidence

    ../../snook-api/.venv/bin/python raaga/console.py evidence/raaga estate-phase-2 ingest-customer-profile@mode=full estate-phase-5

Two more runs close the operating day. `estate-phase-2` brings Oracle and
Keyring back (the DAG can walk backwards as well as forwards; a phase is a
set, not a step), and `ingest-customer-profile` runs with the parameter
`mode=full` typed beside Run now: the same job, told to reload rather than
continue, re-reads every row and re-encrypts 46.7M values under the keys
Keyring already holds — the load that once killed Keyring at 12 GB, now
held under its memory policy.

![Run now with a parameter: mode=full](evidence/raaga/raaga-05-run-now-ingest-customer-profile.png)
![The Runs page at the end of the day: the reload SUCCESS, phase 5 after it](evidence/raaga/runs-final.png)

| | |
|---|---|
| Rows | 10,000,000 |
| Values protected | 116,667,359 — 46,667,359 re-encrypted through Keyring under the keys it already held |
| Wall | 1,392 s; Keyring 1.2 GB throughout |

Then `estate-phase-5`: everything but Raaga, the lake, metrics and lineage
is stopped. The authoring UI goes too; the contracts are written.

![Run now: estate-phase-5](evidence/raaga/raaga-09-run-now-estate-phase-5.png)
![SUCCESS](evidence/raaga/raaga-10-runs-estate-phase-5-success.png)

`evidence/raaga/runs.txt` is the whole day as Raaga recorded it, in order,
failures included; `evidence/estate/*.txt` is what the machine looked like
at every phase.

## 13. Metrics, traces and lineage

    ../../snook-api/.venv/bin/python evidence.py observability evidence/observability
    ../../snook-api/.venv/bin/python evidence.py lineage evidence/lineage raw.customer_profile raw.card_txn raw.branch

**13.1 Grafana.** Every snook-run pushes its run metrics to the Pushgateway
at the end of a run; Prometheus scrapes it; the `snook-platform` dashboard
reads it: last run per pipeline, runs per day, run and step durations,
failed steps, time since last success, DQ verdicts, rows extracted. The
customer profile's last run is the day-3 incremental, which is why its
rows-extracted panel reads zero — the dashboard is about the last run, and
the last run found nothing new.

![Grafana: the snook-platform dashboard](evidence/observability/grafana-snook-platform.png)

snooketl has its own dashboard, `snooketl pipelines`, from the last-run
gauges each run pushes: outcome and duration per pipeline, rows read per
source and written per target, and for the dimension what the last merge
did — versions closed, opened, unchanged. Until this run it pushed nothing,
which is why the platform dashboard above shows only ingestion
(`snooketl` 72f8a92 added the push and a `metrics` subcommand that replays
a manifest; the four runs here were replayed from theirs).

![Grafana: the snooketl pipelines dashboard](evidence/observability/grafana-snooketl-pipelines.png)

**13.2 Prometheus and the Pushgateway.** The same series at the source: the
query page for `snook_run_last_succeeded`, the targets page, and the
Pushgateway's groups, one per pipeline.

![Prometheus: snook_run_last_succeeded](evidence/observability/prometheus-snook-run-last-succeeded.png)
![Prometheus targets](evidence/observability/prometheus-targets.png)
![Pushgateway groups](evidence/observability/pushgateway-groups.png)

**13.3 A trace.** snook-run exports a span per step over OTLP to the
collector, which forwards to Tempo; Grafana Explore shows one run's trace,
found by service name.

![Tempo: one run's trace in Grafana Explore](evidence/observability/tempo-trace-snook-run.png)

**13.4 Lineage in Marquez.** Every run reports OpenLineage events to
Marquez, with a column-level lineage facet: for each output column, the
input column it came from and whether it was protected on the way. Marquez's
home page lists the jobs it has seen; searching a table opens its graph.

![Marquez: jobs and datasets](evidence/lineage/marquez-search-raw.branch.png)
![raw.customer_profile: Oracle table → job → lake table, every column](evidence/lineage/marquez-lineage-raw.customer_profile.png)
![raw.card_txn: two feed files → two jobs → one table](evidence/lineage/marquez-lineage-raw.card_txn.png)
![raw.branch](evidence/lineage/marquez-lineage-raw.branch.png)

The governance bundle each run writes for Raaga
(`evidence/runs/<pipeline>/raaga-evidence.json`) carries the same events,
so the lineage in Marquez and the evidence Raaga imported come from one
emission.

## 14. Raaga, at the end of the day

    ../../snook-api/.venv/bin/python raaga/console.py evidence/raaga

The console's pages after the last run: the overview, the jobs, the runs,
the environment, the lineage Raaga assembled from the evidence bundles.

![Overview](evidence/raaga/raaga-01-overview.png)
![Runs](evidence/raaga/raaga-05-runs.png)
![Environments](evidence/raaga/raaga-03-environments.png)
![Lineage](evidence/raaga/raaga-04-lineage.png)

What is still running is phase 5 — Raaga, the lake, metrics, lineage — so
the pages above can be opened live: Raaga on http://127.0.0.1:5174, Grafana
on :3000, Marquez on :3001. `./estate.sh 0` stops it all; `./estate.sh purge`
also deletes every container, volume and the demo's state.

## What went wrong, and what changed

`README.md` lists the findings of this run with the commits that answered
them: the ten-million-term merge filter, parameter expansion before
planning, the VM's lost Desktop folder, the lingering daemon parent, the
invalid lineage producer, Raaga's uninstallable dependency, and host memory
as the new ceiling.
