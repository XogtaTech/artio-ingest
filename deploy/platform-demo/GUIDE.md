# The platform, one business day at a time

A retail bank's day, on this machine, from nothing: three source systems,
three ingestions released by control files, a customer dimension that
remembers every version, two gold tables, every step driven by Raaga and
every touchpoint on the record. This is the third complete run; the two
before it are in `GUIDE-previous.md` and in git.

**The shape.** Every ingestion is a *full daily snapshot* of its source,
landed in a bronze table partitioned by the business day the control file
named. The silver customer dimension is SCD2 over the day's snapshot, its
versions dated by that ingested day. The gold tables aggregate the day's
partitions and the dimension's current rows, and own one day of themselves
per run.

| Layer | Table | Built by | Keyed on the day how |
|---|---|---|---|
| bronze | `raw.customer_profile` | snook-run, from Oracle, `load.mode: snapshot` | partition `business_date` |
| bronze | `raw.card_txn` | snook-run, from the mainframe EBCDIC feed, PAN tokenised | partition `business_date` |
| bronze | `raw.branch` | snook-run, from Postgres | partition `business_date` |
| silver | `silver.customer_dim` | snook-etl SCD2 | `effectiveFrom: business_date`; absent keys closed on the day |
| gold | `gold.customer_txn_summary` | snook-etl | rows carry `business_date`; the day's rows replaced per run |
| gold | `gold.branch_performance` | snook-etl | rows carry `business_date`; the day's rows replaced per run |

**Who drives it.** Raaga. The operator starts a day (the estate's phase 2)
and, from day 2, applies the day's source changes; after that the day is
Raaga's. A control file releases each ingestion and hands its
`business_date` to the run; the ETL that depends on an ingestion runs once
when it completes, with the same `business_date`, because a dependent run
inherits the parameters of the runs it waited for; and the estate moves
between phases as the work that needs them completes.

## 0. Start from nothing

    ./estate.sh purge          # every container, volume and the demo's state
    ./estate.sh 1              # the constant plane: Raaga, the lake, metrics, lineage, authoring
    SNOOK_BIN=$HOME/.snook/bin ../../../raaga/.venv/bin/python raaga/register.py

The purge takes Raaga's Postgres and Marquez's data volumes with it now
(`docker rm -f -v`, then a volume prune): the first purge of this run left
65 runs of history behind, because `rm -f` alone leaves the anonymous
volume a `docker run` container keeps its data in.

![Raaga after registration: eleven jobs, no runs](evidence/raaga/overview-day1.png)

## 1. The contracts: a snapshot a day, one partition per day

Three lines make an ingestion a daily snapshot. `schema.added` stamps the
business day on every row from `${run.business_date}`, which is what the
control file said (`business_date`, or `effective_date`, or `as_of`), else
the operator's `-business-date`, else the run's own date; `load.mode:
snapshot` with `partition_by` makes the load own that day's partition and
no other.

```yaml
schema:
  added:
  - name: business_date
    type: date
    value: ${run.business_date}
destination:
  load:
    mode: snapshot
    partition_by: business_date
```

The card feed (`contracts/card-txn.yaml`, EBCDIC, PAN tokenised by
Custody), the KYC profile (`contracts/customer-profile-kyc.yaml`, Oracle,
no watermark any more: the whole table every day) and the branch master
(`contracts/branch-lookup.yaml`, Postgres) all say it. snook-load creates
the table with an identity partition on the column the first time, and
every run after that deletes the day's rows and adds its files in one
commit, so a day loaded twice is one day's rows and a reader never sees
the day empty or doubled. A snapshot into a table partitioned some other
way is refused with the table's actual spec.

{{CONTRACT_UI}}

## 2. Raaga's graph

`raaga/register.py` registers eleven jobs and their schedules:

| Job | Released by | Waits for | Then |
|---|---|---|---|
| estate-phase-2 | the operator | | Oracle and Keyring up |
| oracle-day-changes | the operator, `business_date=…` | | a day's changes in Oracle |
| ingest-customer-profile | `customer_profile_*.ctl` | estate-phase-2 | `raw.customer_profile`, one partition |
| etl-customer-dim-scd2 | its dependency completing | ingest-customer-profile | `silver.customer_dim` |
| estate-phase-3 | its dependency completing | etl-customer-dim-scd2 | Custody up, Oracle and Keyring stopped |
| ingest-card-txn | `card_txn_*.ctl` | estate-phase-3 | `raw.card_txn`, one partition |
| estate-phase-4 | its dependency completing | ingest-card-txn | branch Postgres up, Custody stopped |
| ingest-branch | `branch_*.ctl` | estate-phase-4 | `raw.branch`, one partition |
| etl-customer-txn-summary | its dependencies completing | ingest-card-txn, etl-customer-dim-scd2 | `gold.customer_txn_summary` |
| etl-branch-performance | its dependencies completing | ingest-branch, ingest-card-txn | `gold.branch_performance` |
| estate-phase-5 | its dependencies completing | both gold jobs | only the constant plane left up |

Two things in Raaga make "its dependency completing" mean what it says.
A job that only waits for others has no clock: its slot is the moment the
latest of its dependencies last finished, the ledger's claim on that slot
makes it one run, and the upstream finishing again tomorrow makes a new
slot. And a dependent run inherits the parameters of the runs it waited
for: the Agent reports every `RAAGA_PARAM_*` a run had in its outcome, the
scheduler keeps them, and a dispatch for a dependent job carries them as
its own, so the SCD2 build runs for the day the control file named without
anyone typing it again.

![The jobs page](evidence/raaga/jobs-graph.png)

## 3. Day 1

The operator's part of day 1 is three commands and three files. Everything
between them is Raaga's.

    # the estate's phase 2 from the console (Run now) or the API
    ./oracle/load.sh 10000000                              # day 1 only: the KYC table itself
    cp .state/data/customer_profile_2026-09-01.ctl .state/landing/    # → ingest, SCD2, phase 3
    cp .state/data/card_txn_2026-09-01.dat .state/landing/            # data first,
    cp .state/data/card_txn_2026-09-01.ctl .state/landing/            # then the marker → ingest, phase 4
    docker exec -i snook-src-pg psql -U snook -d sourcedb < postgres/branches.sql   # day 1 only
    cp .state/data/branch_2026-09-01.ctl .state/landing/              # → ingest, both gold tables, phase 5

| Run | Released by | Rows | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 11 s |
| ingest-customer-profile | `customer_profile_2026-09-01.ctl` | 10,000,000 → `raw.customer_profile`, partition 2026-09-01 | 429 s |
| etl-customer-dim-scd2 | the ingestion completing, `business_date` inherited | 10,000,000 versions opened on 2026-09-01 | 135 s |
| estate-phase-3 | the SCD2 build completing | | 119 s |
| ingest-card-txn | `card_txn_2026-09-01.ctl` (size, sha256 and count reconciled) | 2,000,000 → `raw.card_txn`, partition 2026-09-01 | 66 s |
| estate-phase-4 | the card feed completing | | 8 s |
| ingest-branch | `branch_2026-09-01.ctl` | 60 → `raw.branch`, partition 2026-09-01 | 1 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,545,810 customers with activity, each with the segment the dimension holds for them | 12 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 4 s |
| estate-phase-5 | both gold jobs completing | | 4 s |

The bronze tables were created by their first load, each with an identity
partition on `business_date`; the loader's own words on the record:

```
snook-load: created raw.customer_profile from the written schema, partitioned by business_date
snook-load: pushed 33 file(s) to s3://warehouse/landed/customer_profile
snook-load: replaced partition business_date=2026-09-01 of raw.customer_profile
```

Day 1 also found four faults on the way, each fixed and committed before
the run went on (README findings 1, 4 and 5, and the `-add` the SQL extract
had never had): the profile snapshot ran twice for nothing before its
added column stopped reading as schema drift, the card feed's first run
was refused for want of `create_if_absent`, the customer summary panicked
on a pushed-down alias, and the branch pipeline filtered a block on a
column it had not declared. The runs page carries all of it:

![Runs: day 1](evidence/raaga/runs-day1.png)

The landing folder after the day: the card feed archived by its contract,
the two table jobs' markers marked used by the Agent.

```
.state/archive:  card_txn_2026-09-01.ctl  card_txn_2026-09-01.dat
.state/landing:  branch_2026-09-01.ctl.used  customer_profile_2026-09-01.ctl.used
```

## 4. Day 2

Day 2 is the day that tells whether the design holds: the same three
control files, but now every table has a yesterday. The operator's part:

    # estate-phase-2 from the console or the API
    # oracle-day-changes with business_date=2026-09-02 (100,000 profiles move, change segment or close)
    cp .state/data/customer_profile_2026-09-02.ctl .state/landing/
    cp .state/data/card_txn_2026-09-02.dat .state/landing/; cp .state/data/card_txn_2026-09-02.ctl .state/landing/
    cp .state/data/branch_2026-09-02.ctl .state/landing/

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 19 s |
| oracle-day-changes | the operator, `business_date=2026-09-02` | 100,000 profiles changed in Oracle | 31 s |
| ingest-customer-profile | `customer_profile_2026-09-02.ctl` | 10,000,000 → partition 2026-09-02 | 336 s |
| etl-customer-dim-scd2 | the ingestion completing | 9,906,740 unchanged; 93,260 versions closed on 2026-09-02 and reopened; 186,520 rows written; 0 absent | 116 s |
| estate-phase-3 | the SCD2 build completing | | 29 s |
| ingest-card-txn | `card_txn_2026-09-02.ctl` | 2,000,000 → partition 2026-09-02 | 58 s |
| estate-phase-4 | the card feed completing | | 8 s |
| ingest-branch | `branch_2026-09-02.ctl` | 60 → partition 2026-09-02 | 3 s |
| etl-customer-txn-summary | (by hand, see below) | the day's customers with activity, segments from the dimension as it now stands | 12 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches for the day | 4 s |
| estate-phase-5 | both gold jobs completing | | 4 s |

Oracle stamped 100,000 profiles as updated; 93,260 of them differed in a
column the dimension tracks, and the dimension opened a version for
exactly those. The other 6,740 were touched without a tracked value
changing, and the dimension, correctly, did nothing for them.

Two things went wrong on day 2, both in the platform and both fixed before
the day went on (README findings 6 and 8). The first SCD2 merge had not
committed after forty-eight minutes: for every unchanged incoming row it
scanned the frame of rows being superseded, rebuilding each row's key as
an Iceberg expression on the way, ten million times a hundred thousand.
With the superseded keys kept as a set the same merge took 116 s. And the
first version of Raaga's dependency slot fired a job when the *latest* of
its dependencies completed: the rebuilt dimension released the customer
summary before the card feed had run, the summary's completion released
phase 5, and phase 5 stopped Custody under the day-2 card feed. Every
dependency must now have completed since the job's own last outcome; the
summary was requested by hand once for this day because its premature run
had consumed the dimension's completion.

![Runs: day 2](evidence/raaga/runs-day2.png)

## 5. Day 3

{{DAY3}}

## 6. What a reader sees

{{TABLES}}

## 7. Lineage and metrics

{{LINEAGE}}

## 8. The estate, and what it cost

{{ESTATE}}

## 9. What the run found

The README's findings list what this run found and what changed because
of it: `README.md`.
