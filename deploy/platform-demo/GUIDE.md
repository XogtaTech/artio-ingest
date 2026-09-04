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

In the authoring UI the same choice is the contract page's load mode,
`snapshot (full load, one partition per day)`, with a *Partition by* field
beside it; the API renders `load.partition_by` from it and reads it back.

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

Day 3 is the day to judge by: the same two operator actions, and from
there not one request typed. Every ETL and every estate transition was
released by its dependencies completing, with the business day inherited
from the ingestion that started it.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 19 s |
| oracle-day-changes | the operator, `business_date=2026-09-03` | 100,000 profiles changed | 32 s |
| ingest-customer-profile | `customer_profile_2026-09-03.ctl` | 10,000,000 → partition 2026-09-03 | 340 s |
| etl-customer-dim-scd2 | the ingestion completing | 9,906,712 unchanged; 93,288 closed on 2026-09-03 and reopened | 127 s |
| estate-phase-3 | the SCD2 build completing | | 25 s |
| ingest-card-txn | `card_txn_2026-09-03.ctl` | 2,000,000 → partition 2026-09-03 | 55 s |
| estate-phase-4 | the card feed completing | | 9 s |
| ingest-branch | `branch_2026-09-03.ctl` | 60 → partition 2026-09-03 | 2 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,546,292 customers with activity | 14 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 4 s |
| estate-phase-5 | both gold jobs completing | | 4 s |

From the first control file to the estate closed: eleven minutes, of
which the operator spent none waiting on a console.

![Runs: day 3](evidence/raaga/runs-day3.png)

One correction after the three days: the gold pipelines I had rewritten
named their tables without the lake catalog, so days 1 to 3 of gold had
gone to snook-etl's local warehouse. With `catalog: lake` on the targets,
both gold jobs were run again for each of the three days through Raaga
with `business_date` as the run parameter, six runs of 4 to 14 s, each
replacing only its own day's rows.

## 6. What a reader sees

Every probe below is a snook-etl pipeline in `etl/` run against the lake
after day 3, rendered by `evidence.py tables`.

**The bronze tables, one partition per business day** (`probe_bronze_partitions`):

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-01 | 2000000 | 10000000 | 60 |
| 2026-09-02 | 2000000 | 10000000 | 60 |
| 2026-09-03 | 2000000 | 10000000 | 60 |

![bronze partitions](evidence/tables/table-probe.bronze_partitions.png)

**The silver dimension's versions by the day they started** (`probe_silver_versions`):
9,813,452 customers still on their day-1 version, 93,260 opened on day 2
and 93,288 on day 3, and 186,548 day-1 versions closed — the changed
customers' first versions. Ten million rows are current; nothing was
deleted by absence, because no customer left the snapshots.

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-01 | false | false | 186548 |
| 2026-09-02 | true | false | 93260 |
| 2026-09-03 | true | false | 93288 |
| 2026-09-01 | true | false | 9813452 |

![silver versions](evidence/tables/table-probe.silver_versions.png)

**A few customers' histories** (`probe_customer_dim_versions`, the changed
customers 97, 197 and 297): each has a version closed on the day it
changed and an open one that started that day, with `business_date` as
the effective-from.

![customer histories](evidence/tables/table-probe.customer_dim_versions.png)

**The gold tables, one day per run** (`probe_gold_days`): each day's rows
are the day's card activity per customer and per branch; a rerun of a day
replaces that day and no other.

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-01 | 1545810 | 2284592795.559859 | 60 | 1958543818.3499994 |
| 2026-09-03 | 1546292 | 2286948260.7399516 | 60 | 1960806976.3399994 |
| 2026-09-02 | 1545443 | 2288165193.52988 | 60 | 1961550419.3999996 |

![gold days](evidence/tables/table-probe.gold_days.png)

**What a reader of the card feed sees for day 3** (`probe_card_txn`): the
PAN a token, the business day a column:

![raw.card_txn, day 3](evidence/tables/table-probe.card_txn.png)

![gold.customer_txn_summary](evidence/tables/table-probe.customer_txn_summary.png)

![gold.branch_performance](evidence/tables/table-probe.branch_performance.png)

## 7. Lineage and metrics

Every snook-run ingestion emits OpenLineage to Marquez, and since this
run the run's nominal window is its business day, so Marquez lists a feed
read after midnight under the day it was for.

![Marquez: raw.customer_profile](evidence/lineage/marquez-lineage-raw.customer_profile.png)

![Marquez: raw.card_txn](evidence/lineage/marquez-lineage-raw.card_txn.png)

snook-run pushes its metrics to the Pushgateway at the end of every run
and snook-etl at the end of every pipeline; Grafana has a dashboard for
each.

![Grafana: snook platform](evidence/observability/grafana-snook-platform.png)

![Grafana: snooketl pipelines](evidence/observability/grafana-snooketl-pipelines.png)

![Tempo: a snook-run trace](evidence/observability/tempo-trace-snook-run.png)

## 8. The estate, and what it cost

The estate moved between its phases twelve times over the three days,
every transition but the first of each day released by the work that
needed it completing. Phase 2 (Oracle and Keyring) for the profile
snapshot, phase 3 (Custody) for the card feed, phase 4 (branch Postgres)
for the branch master, phase 5 (the constant plane alone) at the close;
peak use under the profile snapshot stayed under 8 GB of the 16 GB the
Colima VM has.

What the run cost, per day, on this machine:

| Day | Operator actions | Runs | Wall, first control file to phase 5 |
|---|---|---|---|
| 1 | 6 (phase 2, the Oracle load, three control files, the branch seed) | 10 plus the faults' retries | 17 min including the faults |
| 2 | 5 (phase 2, the day's changes, three control files) plus one summary by hand | 11 plus the faults' retries | 15 min after the merge fix |
| 3 | 5 | 11 | 11 min |

The estate itself is closed at phase 5 as this is written.

## 9. What the run found

The README's findings list what this run found and what changed because
of it: `README.md`.
