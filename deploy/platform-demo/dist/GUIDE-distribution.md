# The Protected Data Plane: A Retail Bank Running Three Business Days On Premises and Across Three Clouds

A retail bank's data platform, built from nothing and run for three
consecutive business days. PCI tokenization and customer-level encryption
happen during ingestion, before a row lands anywhere; the sources stay on
premises and push the protected data up; every ingestion lands in three
clouds at the same time, AWS, Google Cloud and Azure; the ETL runs on a
different cloud each day, and disaster-recovery replicas on the other two
keep up on their own. Every contract was authored in the snook UI, every
pipeline in the snooketl editor, every step driven by Raaga, and every
number below measured on the run it describes.

## What you will see

1. **The platform assembled, from nothing** (1 to 6). The estate comes up,
   the contracts are composed in the authoring UI without a line typed by
   hand, the pipelines are drawn in the editor, a Kafka topic joins as a
   fifth source, and Raaga's graph shows the jobs and what waits on what.
2. **Lean engines: Go, no JVM, no cluster** (4). The extract, the loader
   and the ETL are single static binaries in a 31.6 MB image — the same
   build on the laptop and in all three clouds, starting instantly,
   bounded in memory, with nothing to provision or keep warm between runs.
3. **PCI tokenization and customer-level encryption during ingestion,
   before landing on any cloud** (2, 8 to 10, 13). The card number is
   tokenized through Custody and the person's names, birth date and address
   are encrypted under that customer's own key through Keyring, inside the
   extract stream — so no clear value reaches a disk, a lake or a cloud.
4. **On premises, push based** (7 to 10). The sources stay where they are
   and nothing in the cloud reaches into the premises: the extract runs
   beside the sources, protects the data, and pushes the day's shards up
   to each cloud's landing prefix, with the control plane releasing the
   work and this machine's agent connecting outbound only.
5. **Ingestion into three clouds at the same time** (7 to 10). One load
   commits the same files into S3 with Glue, GCS with BigLake and ADLS
   with Databricks Unity Catalog, in a single pass, with a Vault for every
   credential and no secret in a contract, an argument or a log.
6. **Three business days, the ETL on a different cloud each day** (8 to 10).
   Day 1 builds on AWS, day 2 on Google Cloud, day 3 on Azure — the same
   pipelines, the catalog's name the only change — and the dimension's
   lineage runs continuously through all three.
7. **The source's schema changes under a running platform** (9). A column
   the business wants arrives and one nobody uses is retired, in the
   relational source and in the mainframe copybook on the same day; the
   contracts are edited in the UI and the day lands without a rebuild, in
   all three catalogs at once.
8. **An erasure that does not have to find the copies** (10, 13). A
   deletion request arrives on day 3; one key is destroyed and the
   person's data is ciphertext wherever it was copied, in three clouds,
   without a row being searched for or deleted — and the next day's
   snapshot cannot quietly reinstate them.
9. **Disaster recovery, continuously, on the other providers** (11). A
   replicator runs on whichever cloud owns the workload and pushes each
   table to the other two as it is built — seconds behind, without a
   trigger — and what that depends on at volume is stated plainly.
10. **The record** (12 to 15). What a reader sees in the tables, what
   protected the data, lineage and metrics, and what the estate cost.

Each section says what happens and ends with what a reader can check.
Every number was measured on the run it describes; the one place a figure
is extrapolated says so.

## The run in numbers

Every figure measured on the run this document describes.

| Measure | This run |
|---|---|
| Business days | 3, consecutive |
| Clouds written on every ingestion | 3 — Glue over S3, BigLake over GCS, Unity Catalog over ADLS |
| Clouds the ETL ran on | 3, one per day: EKS, GKE, AKS |
| Rows ingested per day | about 13 million, across four sources |
| **Cores allocated** | **3 — one beside the sources, two in the cloud** |
| Cores utilised | under 3% of the twelve available to ingestion; 68% of the ETL's two |
| CPU per business day | 8 min 32 s — 4 min 44 s ingesting, 3 min 47 s building |
| Peak memory | 597 MiB ingesting 10 million rows; 5.6 GiB for the heaviest pipeline |
| ETL image | 31.6 MB, one static binary, no JVM and no cluster |
| Replication lag | the day's dimension reached AWS 3 s and GCP 11 s after it was built |
| Replicated per day | 1.25 GB to each of two replicas |
| Catalogs agreeing after the schema change | 3 of 3, column for column |
| Erasure | one key destroyed; the next snapshot refused in 3 s |

The two figures worth holding on to are the cores and the CPU minutes: a
ten-million-customer bank's business day — four sources ingested into
three clouds with tokenization and per-customer encryption inside the
stream, then a dimension and three gold tables built — costs three cores
and about eight and a half CPU-minutes. What it does not cost is a cluster
kept warm between runs.

**The shape.** Every ingestion is a *full daily snapshot* of its source,
landed in a bronze table partitioned by the business day the control file
named. The silver customer dimension is SCD2 over the day's snapshot, its
versions dated by that ingested day, written copy-on-write so that every
engine can read it. The gold tables aggregate the day's partitions and the
dimension's current rows, and own one day of themselves per run.

| Layer | Table | Built by | Keyed on the day how |
|---|---|---|---|
| bronze | `raw.customer_profile` | snook-run, from Oracle, `load.mode: snapshot` | partition `business_date` |
| bronze | `raw.card_txn` | snook-run, from the mainframe EBCDIC feed, PAN tokenised | partition `business_date` |
| bronze | `raw.branch` | snook-run, from Postgres | partition `business_date` |
| bronze | `raw.customer_event` | snook-run, from a Kafka topic, one bounded window a day | partition `business_date` |
| silver | `silver.customer_dim` | snook-etl SCD2, copy-on-write | `effectiveFrom: business_date`; absent keys closed on the day |
| gold | `gold.customer_txn_summary` | snook-etl | rows carry `business_date`; the day's rows replaced per run |
| gold | `gold.branch_performance` | snook-etl | rows carry `business_date`; the day's rows replaced per run |
| gold | `gold.digital_engagement` | snook-etl | rows carry `business_date`; the day's rows replaced per run |

**Who drives it.** Raaga. The operator starts a day (the estate's phase 2)
and, from day 2, applies the day's source changes; after that the day is
Raaga's. A control file releases each ingestion and hands its
`business_date` to the run; the ETL that depends on an ingestion runs once
when it completes, with the same `business_date`, because a dependent run
inherits the parameters of the runs it waited for; and the estate moves
between phases as the work that needs them completes.

## 1. Start from nothing

    ./estate.sh purge          # every container, volume and the demo's state
    ./estate.sh 1              # the constant plane: Raaga, the lake, metrics, lineage, authoring
    SNOOK_BIN=$HOME/.snook/bin ../../../raaga/.venv/bin/python raaga/register.py

![Raaga after registration: eleven jobs, no runs](evidence/raaga/overview-day1.png)

## 2. The contracts, authored in the snook UI

Nothing here was written by hand into a contract. A reviewer walks the
authoring UI for each source; the contract at the end is composed by the
page, validated by `snook-run validate` inside it, and written to
`contracts/` by the API. The walk is scripted (`ui/journey.py`) so that
every step is on the record as a screenshot.

**2.1 The KYC customer profile (Oracle).** A connection by reference — the
DSN named by its environment variable `KYC_DSN`, never typed into the
page — the table, and a schema read of 200 sample rows across the 50
fields.

![The source, through a connection by reference](evidence/ui/customer-profile-kyc/02-source.png)
![Schema read](evidence/ui/customer-profile-kyc/03-schema-read.png)

**2.2 Classification, and what to do about it.** Nineteen recognisers
across Canada and the United States propose a class for each column; the
reviewer decides, column by column, and every kind of protection the
platform has is used on this one table:

| Columns | Class | Decision | Done by |
|---|---|---|---|
| FIRST_NAME, MIDDLE_NAME, LAST_NAME, DOB, ADDR_LINE1 | pii | **encrypt**, under the customer's own key (subject `customer`, keyed by CUSTOMER_ID) | Keyring: one key per person, so one person can be erased |
| SSN, ID_DOC_NUMBER | pii | **format-preserving encryption**, column tweak | snook, FF1 under the dataset key: still looks like an SSN, joins and validates as one |
| EMAIL | pii | **pseudonymize**, dataset scope | snook: the same address gives the same pseudonym across the dataset, so joins survive |
| PHONE_MOBILE, PHONE_HOME, PHONE_WORK | pii | **mask**, last 4 kept | snook |
| POSTAL_CD | pii | **mask**, last 3 kept | snook |
| CITY | pii | in the clear, by decision | |

![Classified](evidence/ui/customer-profile-kyc/04-classified.png)
![Decisions](evidence/ui/customer-profile-kyc/05-decisions.png)

**2.3 The added column, the snapshot, the partition.** On the Contract
page the mapping panel adds `business_date` from `${run.business_date}`;
the load mode is `snapshot` with *Partition by* `business_date`; the table
is not in the catalog yet, so *Create it on the first run* is ticked.

![Added column](evidence/ui/customer-profile-kyc/06-added-column.png)
![Contract](evidence/ui/customer-profile-kyc/08-contract.png)
![Validated and saved](evidence/ui/customer-profile-kyc/09-validated.png)

**2.4 The card feed (mainframe EBCDIC).** The source is a landing pattern
and a copybook; snook-decode reads a bounded sample from the file to
propose the schema; the classifier finds the PAN, and the decision is
**vault-token**: the PAN leaves the extract as a token issued by Custody,
and nothing downstream ever holds cardholder data.

![Card: source](evidence/ui/card-txn/02-source.png)
![Card: classified](evidence/ui/card-txn/04-classified.png)
![Card: decisions](evidence/ui/card-txn/05-decisions.png)
![Card: contract](evidence/ui/card-txn/08-contract.png)

**2.5 The branch master (Postgres).** Sixty rows, and still three
decisions: the manager's name encrypted under the branch's key, the
manager's email pseudonymised, the phone masked.

![Branch: decisions](evidence/ui/branch-lookup/05-decisions.png)
![Branch: contract](evidence/ui/branch-lookup/08-contract.png)

What the three contracts have in common, as the page composed it:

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
  create_if_absent: true
```

## 3. The pipelines, authored in the snooketl editor

The silver and gold pipelines were built in snooketl's editor — the
canvas, the inspector, Save — against a control plane that keeps the
pipelines in `etl/` and lets snook-etl judge every save. The walk is
scripted too (`ui/etl-journey.py`): Add source, columns, filters, Add
join, Group and aggregate, Add target load, the run parameters, Save.

**The customer dimension (SCD2).** One source, the day's partition of
`raw.customer_profile`; the target load `scd2` keyed on CUSTOMER_ID,
tracking city, state, postal code, branch, segment, KYC status and
rating, status; *Effective from* `business_date`; deletes arrive by
absence from a full snapshot, dated by the `business_date` parameter.

![SCD2: the source block](evidence/ui/etl/customer_dim_scd2/02-block-df_profile.png)
![SCD2: the target load](evidence/ui/etl/customer_dim_scd2/03-target-silver-customer_dim.png)

**The customer transaction summary.** The day's card feed, three
passthroughs grouped by day and customer (purchases, returns, declines),
two left joins, a fourth join to the dimension's current rows for the
segment, and an overwrite that owns only the day's rows.

![Summary: purchases](evidence/ui/etl/customer_txn_summary/04-join-purchases.png)
![Summary: the target load](evidence/ui/etl/customer_txn_summary/10-target-gold-customer_txn_summary.png)

**Branch performance.** The day's card feed joined to the day's branch
snapshot, grouped by branch.

![Branch performance: the join](evidence/ui/etl/branch_performance/04-join-by_branch.png)

## 4. The engines: Go, no JVM, no cluster to keep warm

Three binaries do the work. `snook-extract` reads a source and protects
the data as it streams; `snook-load` commits the protected shards into
each catalog; `snook-etl` runs the pipelines. They are Go, statically
linked, and that is the reason several of the claims in this document are
possible at all.

| | |
|---|---|
| The ETL image | 31.6 MB, one binary on a distroless base |
| The agent image, with the ETL and the demo's pipelines inside | 108 MB |
| Runtime | no JVM, no driver, no executors, no cluster to provision or keep warm |
| Start | a pipeline is a process; it begins working immediately rather than acquiring a cluster |
| Memory | bounded and told to the run — 2 GiB of working set under a 4.5 GiB ceiling, spilling joins to the pod's disk rather than dying |
| The pod it ran in | 6 GiB requested, 6.8 GiB limit, two vCPU at the limit |

What that bought, measured on this run: the SCD2 over ten million rows in
**2 m 21 s** on EKS, **3 m 32 s** on GKE and **2 m 27 s** on AKS — one pod,
one node, no cluster behind it — and each gold table in between thirteen
and seventy-seven seconds. A day's four pipelines finish in about four
minutes. On the ingestion side the extract streams ten million rows out of
Oracle, tokenizes the card number through Custody and encrypts each
person's fields under their own key through Keyring *inside the stream*,
and writes the day's Parquet shards in about seven minutes on a laptop.

**What each kind of work actually costs.** Measured on this run, by
sampling the process's own resident memory on this machine and the
container's working set in the pod. Ingestion runs on premises beside the
sources on a 12-core laptop, where nothing constrains it; the ETL runs in
one pod with 6 GiB requested, a 6.8 GiB limit, and a hard ceiling of two
cores. Cores are allocated whole, so they are stated whole; the busy
column is how much of that allocation the run actually kept working —
CPU time over wall time, averaged across the run rather than at its peak.

*Ingestion — four sources, four shapes:*

Ingestion ran unconstrained on the laptop, so its allocation is the whole
machine — and the utilisation says how little of it was wanted:

| Source | Shape | Rows | Wall | Peak memory | CPU | Cores allocated | Utilised |
|---|---|---|---|---|---|---|---|
| Oracle KYC profile | relational, tokenized and encrypted in the stream | 9,999,999 | 11 m 39 s | 597 MiB | 214 s | 12 | 2.6% |
| Mainframe card feed | EBCDIC, fixed-width copybook, PAN tokenized | 2,000,000 | 2 m 49 s | 1,114 MiB | 58 s | 12 | 2.9% |
| Kafka customer events | streaming, one bounded daily window | 1,000,000 | 1 m 24 s | 241 MiB | 12 s | 12 | 1.2% |
| Postgres branch master | relational, manager names encrypted | 60 | 19 s | 99 MiB | under a second | 12 | 0.3% |

Each of those figures is for a single pass that also *writes to three
clouds* — the protection, the Parquet encoding and three catalog commits
are all inside the wall time.

**Read the ingestion wall times as an uplink measurement, not an engine
one.** These runs pushed from a laptop over domestic WiFi. A speed test
against a nearby Toronto server reports 255 Mbit/s upload; the three
destinations are US regions (us-east-1, us-central1, East US), so the rate
actually achieved across the continent is lower than that. The profile
snapshot alone encodes about 3.3 GB of Parquet and sends it three times,
so roughly 10 GB leaves the machine — several minutes of the eleven are
the wire, not the work. A bank running this beside its own sources, on its
own link, would see materially shorter ingestion times for the same rows;
the CPU and memory figures beside them are the engine's and would not
change.

*ETL — the day's four pipelines, all in one pod:*

The ETL had a hard ceiling of two, and used most of it:

| Pipeline | Rows out | Wall | Peak working set | CPU | Cores allocated | Utilised |
|---|---|---|---|---|---|---|
| `silver.customer_dim`, SCD2 over 10 M rows | 10 M compared | 1 m 54 s | 4,480 MiB | 148 s | 2 | 65% |
| `gold.customer_txn_summary` | 1,546,292 | 33 s | 5,772 MiB | 45 s | 2 | 68% |
| `gold.digital_engagement` | 17 | 18 s | 2,703 MiB | 21 s | 2 | 58% |
| `gold.branch_performance` | 60 | 14 s | 1,784 MiB | 13 s | 2 | 46% |

Two things in that pair of tables are worth pausing on.

**Ingestion is nearly free, and it streams.** Ten million customer rows
are read from Oracle, the card number tokenized through Custody, the
names, birth date and address encrypted under each customer's own key
through Keyring, encoded to Parquet and committed into three clouds — in
**597 MiB** of memory. Nothing is buffered; protection happens row by row
inside the stream. The EBCDIC feed is the memory-heaviest of the four at
1.1 GiB because a fixed-width record has to be decoded and re-laid out,
and it is still an order of magnitude below what the ETL needs.

**One core is enough for ingestion.** Twelve were available and under 3%
of them was wanted — a third of a single core at the busiest. That is the uplink note showing up a
second time: the extract spends its wall time waiting for bytes to leave
rather than computing, which is also why its memory figure is so small —
a stream that is never ahead of the network has nothing to hold. A faster
link shortens these runs without needing another core.

**Two cores are enough for the ETL, and two is what it had.** The heaviest
pipeline kept about two-thirds of them busy and none reached the ceiling,
so nothing was throttled and a third core would have idled. Worth knowing
for anyone sizing this: the container is capped at two cores by its
cgroup, but `nproc` inside reports the node's four, so the Go runtime
sizes its scheduler for four and the kernel throttles it to two. Setting
GOMAXPROCS to the allocation would remove the mismatch; at this
concurrency it costs nothing measurable, and at a tighter ratio it would.

So the whole day's work fits on **three cores**: one beside the sources
and two in the cloud.

**A whole business day costs about eight CPU-minutes.** Ingesting
13,000,001 rows across four sources into three clouds takes 4 m 44 s of
CPU; building the dimension and the three gold tables takes 3 m 47 s more,
in one pod, with no cluster behind it. The heaviest pipeline peaked at
5.6 GiB and the pod's 6.8 GiB limit was never reached — the Go heap is
held to 4.5 GiB and columnar buffers account for the rest, spilling to
the pod's disk rather than failing when a join does not fit. The ETL needs
GiBs where ingestion needs hundreds of MiB for the obvious reason: a join
holds state, a stream does not.

The architectural consequences matter more than the seconds:

- **The same binary everywhere.** The laptop, EKS, GKE and AKS run the
  identical build. That is what makes "the catalog's name is the only
  change" true rather than aspirational: there is no per-platform runtime,
  no cluster image to match, no dependency set to reconcile.
- **Nothing to keep warm.** A JVM engine of the Spark family needs a
  cluster — a driver and executors, either long-lived and paid for between
  runs, or started per job and paid for in latency. Here the cost of a
  day's ETL is the seconds it runs, which is why moving the workload
  between three clouds on three days costs nothing but a registration
  change.
- **Protection can live in the stream.** Tokenization and per-customer
  encryption happen inside the extract, row by row, because the extract is
  a process the platform controls rather than a job handed to a cluster.
  No clear value is ever written down for something else to read later.
- **A small image is a small attack surface.** 31.6 MB, no JVM, no package
  manager, no shell in the runtime layer.

**What it gives up, plainly.** These engines are single-node. They scale
by giving a pod more memory and by partitioning the data so a day's work
is local — not by adding executors. At this size that is a straight win;
at a scale where one machine can no longer hold a day's join, a
distributed engine earns its complexity back. The section on the replicas
makes the same kind of statement about volume, and for the same reason:
the honest number is the one that says where the design stops.

## 5. A fifth source: a Kafka stream

The bank's digital channels emit a stream of customer events all day —
logins, balance views, transfers, card locks, support chats — to a Kafka
topic, `retail.customer-events`, a million messages a day. A stream is a
source like any other on this platform: the same contract, the same
protections, the same daily partition. What differs is how the day is
bounded. A topic has no end, so the run takes the end offset of every
partition when it starts and stops there; the messages after them belong
to the next run, and the next run continues from exactly there. One
control file a day releases it, and the day's window replaces the day's
partition.

    # the source joins the estate: one broker, in phase 4 beside the branch Postgres
    ./estate.sh 4
    ./.state/gen-events -brokers 127.0.0.1:9094 -topic retail.customer-events -day 1 -events 1000000

**The contract, authored in the snook UI.** A stream is connection-shaped:
the brokers on a connection shared between pipelines, the topic on the job.
*Read schema* takes a bounded sample of the topic the way a run reads it
and proposes the fourteen keys the messages carry; the reviewer keeps them
as the declared schema, and the classifier sees the same sample.

![The stream source: brokers on the connection, the topic on the job](evidence/ui/customer-events/02-source.png)
![The schema, read from a sample of the topic](evidence/ui/customer-events/03-schema-read.png)

Five decisions, four of them protections a stream needs as much as a
table does:

| Column | Class | Decision |
|---|---|---|
| email | pii | **pseudonymize**, dataset scope: the same address, the same pseudonym, so sessions still join |
| ip_address | pii | **mask**, last 3 kept |
| device | pii | **pseudonymize**, dataset scope |
| session_id | pii | **pseudonymize**, dataset scope |
| customer_id | pii | in the clear, by decision: the join key to the dimension |

![The stream's decisions](evidence/ui/customer-events/05-decisions.png)
![The contract: a topic, a snapshot partitioned by the business day](evidence/ui/customer-events/08-contract.png)

**The gold table, in the snooketl editor.** The day's window of the
stream joined to the dimension's current rows for the customer's segment,
then three passthroughs — engagement, failures, payments — grouped by
day, segment and channel, and an overwrite that owns only the day's rows:
`gold.digital_engagement`.

![Digital engagement: the stream block](evidence/ui/etl/digital_engagement/02-block-df_events.png)
![Digital engagement: the target load](evidence/ui/etl/digital_engagement/10-target-gold-digital_engagement.png)

**Raaga.** Two more jobs: `ingest-customer-events`, released by
`customer_events_*.ctl` and waiting for phase 4, and
`etl-digital-engagement`, released by the ingestion and the SCD2 build
completing; the estate's close now waits for three gold tables.

**A bounded window a day.** The topic is read as a window that starts
exactly where the previous day's ended, on every partition — the offsets
are in the extract manifests — and holds that day's million events and no
other day's. The window is released by the day's control file like any
other source, and the gold table that reads it runs when the ingestion
completes.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| ingest-customer-events | `customer_events_2026-09-01.ctl` | 1,000,000 messages → partition 2026-09-01; `raw.customer_event` created, partitioned by the day | 61 s |
| etl-digital-engagement | the operator, `business_date=2026-09-01` | 15 segment×channel rows for the day | 7 s |
| ingest-customer-events | `customer_events_2026-09-02.ctl` | 1,000,000 messages → partition 2026-09-02, from the offsets the first window ended at | 61 s |
| etl-digital-engagement | the operator, `business_date=2026-09-02` | | 7 s |
| ingest-customer-events | `customer_events_2026-09-03.ctl` | 1,000,000 messages → partition 2026-09-03 | 60 s |
| etl-digital-engagement | the operator, `business_date=2026-09-03` | | 6 s |
| estate-phase-5 | the operator | | 5 s |

```
# raw.customer_event: the three windows, as the extract manifests recorded them (offsets first..last, last exclusive)
2026-09-01  p0:0-166298       p1:0-166850       p2:0-165880       p3:0-166936       p4:0-167446       p5:0-166590
2026-09-02  p0:166298-332735  p1:166850-333310  p2:165880-332534  p3:166936-333904  p4:167446-334272  p5:166590-333245
2026-09-03  p0:332735-499163  p1:333310-499765  p2:332534-499713  p3:333904-500186  p4:334272-501237  p5:333245-499936
```

Every window ends where the next begins, and no event is read twice.

**What a reader sees.** The windows, one per business day, and the first
and last event each holds (`probe_stream_windows`):

| business_date | events | first_event_ts | last_event_ts |
|---|---|---|---|
| 2026-09-01 | 1000000 | 2026-09-01T00:00:00Z | 2026-09-01T23:59:59Z |
| 2026-09-02 | 1000000 | 2026-09-02T00:00:00Z | 2026-09-02T23:59:59Z |
| 2026-09-03 | 1000000 | 2026-09-03T00:00:00Z | 2026-09-03T23:59:59Z |

In the stream's table the email, device and session are pseudonymised, the
IP address is masked to its last three digits, and the customer id stays
in the clear for the join.

The gold table, one day per run (`probe_digital_days`): a million events
a day over fifteen segment-and-channel rows, the failures and the
payments counted:

| business_date | segment_channel_rows | events | failed_events | payments | payment_cents |
|---|---|---|---|---|---|
| 2026-09-01 | 15 | 1000000 | 299457 | 99731 | 12471890065 |
| 2026-09-02 | 15 | 1000000 | 299352 | 100112 | 12595044052 |
| 2026-09-03 | 15 | 1000000 | 299851 | 100186 | 12583946334 |

## 6. Raaga's graph

Eleven jobs and their schedules:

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

A control file is a small JSON marker the sending system drops beside the
data when the data is complete. It names the business day, optionally the
data file and a record count or hash for reconciliation, and it is renamed
`.used` when the run it released succeeds:

```json
{ "business_date": "2026-09-01", "sender": "kyc-operations", "note": "day-1 close: the full KYC profile snapshot is ready to be read" }
```

![The jobs page, with the stream](evidence/raaga/jobs-graph-stream.png)

## 7. One load, several catalogs — and a Vault for every credential

Every ingestion in this run lands the same day in three clouds at once.
Two things make that a record rather than a claim.

**A mirror is a copy; a catalog is told.** A contract's mirrors are
further locations every shard is written to in the same pass as the
primary: one read of the source, byte-identical copies, the digest taken
above the fan-out, any location failing failing the run. The catalogs
named beside them are told about those copies: the run loads once more
per catalog, over its mirror — the same partition replaced, the same
schema evolution, the classification onto that catalog's own column
metadata — and fails closed, naming the catalog, if any commit does not
land. Authored in the UI beside the mirrors:

![The branch contract: a mirror on a second bucket, and the second catalog told](evidence/ui/branch-lookup-also/09-mirrors-and-catalogs.png)

The branch feed on day 3, as the run recorded it:

```
snook-load: pushed 1 file(s) to s3://snook-demo-…/landed/branch
snook-load: replaced partition business_date=2026-09-03 of raw.branch      # Glue
snook-load: classification unchanged for 3 column(s)
snook-load: Glue column parameters set on 3 column(s)
snook-load: replaced partition business_date=2026-09-03 of raw.branch      # BigLake
snook-load: classification unchanged for 3 column(s)
snook-load: -object-prefix @table resolved to abfss://…/__unitystorage/…
snook-load: pushed 1 file(s) to abfss://…
snook-load: replaced partition business_date=2026-09-03 of raw.branch in two commits (this catalog takes one snapshot per update)
snook-load: classification unchanged for 3 column(s)
```

One read of the source, one digest, three catalogs told. Each holds
`raw.branch` partitioned by the business day with the same classification
on its columns. The third line of the Unity commit is the catalog's own
rule showing through: it accepts one snapshot per update, so the loader
replaces a partition in two commits there and one elsewhere — the same
result, reached the way each catalog requires.

**A Vault for every credential.** Every credential the platform reads
lives in a HashiCorp Vault in the estate: one policy over the platform's
paths, an AppRole for each tool, the ids on disk at mode 600 and never
printed. A contract carries a reference — `vault:secret/data/snook/branch#dsn`
— and the run resolves it; the authoring UI takes the reference in the
connection form and never a value. The AppRole reads its policy's paths
and is refused outside them; the Vault survives a restart with its
secrets intact.

## 8. Day 1: the ETL on AWS

The estate comes up, the sources are loaded, and the day is released by
its control files. Every ingestion runs on this machine, beside the
sources, and commits the same protected files into all three clouds'
catalogs in one pass. The day's ETL runs in a pod on EKS, against Glue
over S3.

| Job | Where | Wall | What it did |
|---|---|---|---|
| estate-phase-2 | this machine | 12 s | Raaga, the lake, Oracle and Keyring up |
| ingest-customer-profile | this machine → 3 clouds | 13 m 31 s | 10,000,000 rows → partition 2026-09-01 |
| etl-customer-dim-scd2 | EKS | 2 m 21 s | 10,000,000 rows into a new `silver.customer_dim` |
| estate-phase-3 | this machine | 20 s | Custody up; Oracle and Keyring stopped |
| ingest-card-txn | this machine → 3 clouds | 3 m 29 s | 2,000,000 rows → partition 2026-09-01 |
| etl-customer-txn-summary | EKS | 50 s | 1,545,810 customers with activity |
| estate-phase-4 | this machine | 24 s | branch Postgres and the broker up |
| ingest-branch | this machine → 3 clouds | 24 s | 60 rows → partition 2026-09-01 |
| ingest-customer-events | this machine → 3 clouds | 1 m 31 s | the day's Kafka window → partition 2026-09-01 |
| etl-branch-performance | EKS | 26 s | 60 rows |
| etl-digital-engagement | EKS | 22 s | 15 rows |
| estate-phase-5 | this machine | 7 s | the constant plane alone |

**What a reader can check.** Each ingestion's manifest names three
catalogs and one digest: the same bytes were committed to Glue, BigLake
and Unity Catalog, and no file was uploaded twice.

## 9. Day 2: the source's schema changes; the ETL on Google Cloud

Two sources change shape on the same day, the way a bank's do. The
relational KYC table gains `LOYALTY_TIER`, derived from the credit score,
and retires `PREFERRED_LANG`, which nothing downstream used. The mainframe
feed moves to a new copybook: `REF-CODE-20` is retired and `AUTH-CHANNEL`
appears after the channel. Both contracts are edited in the authoring UI
to match — the schema is re-read from the source, the new column
classified, the retired one dropped from the contract — and the day is
released.

The day's ETL runs on GKE, against BigLake over GCS. Nothing in the
pipelines changes; the catalogs file names a different catalog.

| Job | Where | Wall | What it did |
|---|---|---|---|
| estate-phase-2 | this machine | 19 s | |
| ingest-customer-profile | this machine → 3 clouds | 13 m 14 s | 10,000,000 rows → partition 2026-09-02; `LOYALTY_TIER` added to the table in all three catalogs |
| etl-customer-dim-scd2-gcp | GKE | 3 m 32 s | 186,520 rows: 93,260 versions closed and reopened |
| estate-phase-3 | this machine | 20 s | |
| ingest-card-txn | this machine → 3 clouds | 3 m 7 s | 2,000,000 rows → partition 2026-09-02; `auth_channel` added in all three catalogs |
| etl-customer-txn-summary-gcp | GKE | 1 m 17 s | 1,545,443 customers with activity |
| estate-phase-4 | this machine | 21 s | |
| ingest-branch | this machine → 3 clouds | 16 s | 60 rows → partition 2026-09-02 |
| ingest-customer-events | this machine → 3 clouds | 1 m 22 s | the day's window → partition 2026-09-02 |
| etl-branch-performance-gcp | GKE | 29 s | 60 rows |
| etl-digital-engagement-gcp | GKE | 36 s | 15 rows |
| estate-phase-5 | this machine | 7 s | |

**What a reader can check.** The schema change is one commit and three
catalogs. Afterwards `raw.customer_profile` has 52 columns and
`raw.card_txn` 102 in Glue, in BigLake and in Unity Catalog alike, with
the added column present and the retired one kept and null for rows
written after the source dropped it — so a query written before the change
still runs.

## 10. Day 3: the ETL on Azure, against Unity Catalog

The workload moves again, to AKS, and the day's tables are built through
Databricks Unity Catalog's Iceberg REST endpoint over ADLS. No Databricks
compute runs: the same snook-etl in a pod reads and writes the same
Iceberg tables, and the catalog is the only thing that differs.

| Job | Where | Wall | What it did |
|---|---|---|---|
| estate-phase-2 | this machine | 20 s | |
| ingest-customer-profile | this machine → 3 clouds | 20 m 3 s | 10,000,000 rows → partition 2026-09-03 |
| etl-customer-dim-scd2-azure | AKS | 2 m 27 s | 186,576 rows: 93,288 versions closed and reopened |
| estate-phase-3 | this machine | 12 s | |
| ingest-card-txn | this machine → 3 clouds | 3 m 16 s | 2,000,000 rows → partition 2026-09-03 |
| etl-customer-txn-summary-azure | AKS | 31 s | 1,546,292 customers with activity |
| estate-phase-4 | this machine | 22 s | |
| ingest-branch | this machine → 3 clouds | 18 s | 60 rows → partition 2026-09-03 |
| ingest-customer-events | this machine → 3 clouds | 1 m 22 s | the day's window → partition 2026-09-03 |
| etl-branch-performance-azure | AKS | 13 s | 60 rows |
| etl-digital-engagement-azure | AKS | 18 s | 15 rows |
| estate-phase-5 | this machine | 7 s | |

**Then a deletion request arrived.** Customer 97 asked to be forgotten.
The custodian destroyed that person's key — section 13 has the attestation
— and the day was run again while the system of record still carried them.
The ingestion refused, three seconds in, before a row was written. The
source then deleted the customer and the day was run once more:

| Job | Wall | What it did |
|---|---|---|
| ingest-customer-profile | 3 s | refused: `keyring: subject customer:97 was erased` |
| ingest-customer-profile | 11 m 58 s | 9,999,999 rows → partition 2026-09-03 |
| etl-customer-dim-scd2-azure | 2 m 24 s | 1 row: customer 97's version closed by absence |
| etl-customer-txn-summary-azure | 35 s | 1,546,292 — unchanged, the card feed does not know the person |
| etl-digital-engagement-azure | 19 s | 17 rows, two more than before |

Those two extra rows are the erasure showing downstream. The engagement
table joins each event to the customer's *current* dimension row to get
their segment; customer 97 no longer has one, so their events still count
but group under no segment. Nothing was hidden and nothing was lost — the
events are all there — but they can no longer be attributed to a person.

**What a reader can check.** Three consecutive days, each computed on a
different cloud, in one continuous lineage. `gold.customer_txn_summary`
read from Glue carries all three:

| Snapshot | Built on | Added | Total |
|---|---|---|---|
| day 1 | EKS, against Glue | 1,545,810 | 1,545,810 |
| day 2 | GKE, against BigLake | 1,545,443 | 3,091,253 |
| day 3 | AKS, against Unity Catalog | 1,546,292 | 4,637,545 |

Days 2 and 3 were not built on AWS. They are in the AWS table because the
replicas keep up, which is the next section.

## 11. The replicas, and how they keep up

Silver and gold are built once a day, in whichever cloud owns the workload.
The other two hold replicas. Artio DR keeps them current: one daemon, on
the cloud that owns the workload, replicating outward to both others. It
polls its own catalog, applies whatever snapshots have appeared since its
last pass, and remembers its position on a volume that survives a restart.
Nothing schedules it and nothing triggers it. Raw never crosses — the
ingestion lands it in all three clouds directly — so only the derived
namespaces are replicated.

The same image and the same configuration file are deployed to every
cloud; a single environment variable tells the process which cloud it is
in, and the others become its targets. A workload swap is therefore two
commands, and the direction of disaster recovery follows the workload.

Day 3, measured: the dimension finished building on AKS at 22:59:13.

| Table | Bytes | In Glue | In BigLake |
|---|---|---|---|
| `silver.customer_dim` | 1.16 GB | 22:59:16 (13 s) | 22:59:24 (21 s) |
| `gold.customer_txn_summary` | 88.2 MB | 3 s | 6 s |
| `gold.branch_performance` | 17.0 kB | 1 s | 3 s |
| `gold.digital_engagement` | 11.7 kB | 1 s | 3 s |

**What that depends on.** A table's latency is the poll interval, plus the
bytes divided by egress bandwidth out of the source cloud, plus a few
catalog round trips. At this volume the first and last dominate and the
result looks immediate; at larger volume only the middle term matters, and
it is bounded by egress bandwidth, which is bought rather than tuned. On
this run, untuned, the pairs moved between 21 and 89 MB/s.

The bytes matter more than the bandwidth. Copy-on-write rewrites every
data file holding a changed row, so what crosses is set by the size of the
files touched, not the size of the change: `silver.customer_dim` is
10.19 million records in four files, and a day that changed 93,288
customers rewrote and shipped all of them, 1.16 GB, to each replica. That
is the price of a dimension every engine can read without applying delete
files, and it is the number to scale when sizing: at ten times the rows
the copy still finishes in minutes; at a hundred times it does not, and
the answer is to partition or sort the table so a day's changes are local,
not to make the replicator faster.

## 12. What a reader sees

Every figure below was read back from the tables after day 3.

**The bronze tables, one partition per business day.** Read from Glue,
which holds every day of the run:

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-01 | 2,000,000 | 10,000,000 | 60 |
| 2026-09-02 | 2,000,000 | 10,000,000 | 60 |
| 2026-09-03 | 2,000,000 | 9,999,999 | 60 |

Day 3 has one profile fewer: the customer the bank was asked to forget,
and whom the system of record then deleted.

**The silver dimension.** One lineage across three clouds: a first load of
10,000,000 versions, then a day computed on Google Cloud and a day
computed on Azure, each closing the versions that changed and opening
their replacements.

| Day | Built on | Versions closed and reopened | Records in the table |
|---|---|---|---|
| 2026-09-01 | EKS | — (first load) | 10,000,000 |
| 2026-09-02 | GKE | 93,260 | 10,093,260 |
| 2026-09-03 | AKS | 93,288 | 10,186,548 |

**The gold tables, one day per run**, and the three catalogs agree:

| business_date | customers_with_activity | branches | segment × channel rows |
|---|---|---|---|
| 2026-09-01 | 1,545,810 | 60 | 15 |
| 2026-09-02 | 1,545,443 | 60 | 15 |
| 2026-09-03 | 1,546,292 | 60 | 17 |

**After the schema change**, the same shape in every catalog:

| Catalog | `raw.customer_profile` | `raw.card_txn` | `LOYALTY_TIER` | `PREFERRED_LANG` |
|---|---|---|---|---|
| AWS Glue | 52 columns | 102 columns | present | kept, null after the change |
| Google BigLake | 52 columns | 102 columns | present | kept, null after the change |
| Databricks Unity Catalog | 52 columns | 102 columns | present | kept, null after the change |

**What a reader of the protected columns sees** is the subject of the next
section: the card number is a token, and the person's names, birth date
and address are ciphertext under that customer's own key.

## 13. Custody and Keyring: what protected the data, on the record

Two services do the protection the contracts asked for, and both leave
evidence a reader can check.

**Custody, for the PAN.** Every card row's PAN went out of the extract as
a 16-hex-character token from Custody's vault, over the batch door, 10,000
values a request. The token is the same for the same PAN every day, so
the feed still joins on it; the PAN itself is in the vault and nowhere
else.

After day 1 the vault held 1,171,542 PANs, the distinct cards behind the
day's 2,000,000 transactions, each represented in `raw.card_txn` by a
token. Who may turn a token back into a PAN is a matter of principal and
capability at Custody's gateway, and three test principals show it. One
token from the day-2 feed, presented by each (the PAN masked here; the
settlement principal received it whole):

```
checkout     /v1/detokenize   -> 403 {"error":"forbidden"}
settlement   /v1/detokenize   -> 200 {"entries": [{"token": "9b51edebd1f70e33", "pan": "555555******3359"}]}
display-app  /v1/detokenize   -> 403 {"error":"forbidden"}

checkout     /v1/lookup       -> 400 {"error":"malformed request body"}
settlement   /v1/lookup       -> 403 {"error":"forbidden"}
display-app  /v1/lookup       -> 403 {"error":"forbidden"}

checkout     /v1/attributes   -> 403 {"error":"forbidden"}
settlement   /v1/attributes   -> 403 {"error":"forbidden"}
display-app  /v1/attributes   -> 200 {"attributes": [{"token": "9b51edebd1f70e33", "last4": "3359", "brand": "mastercard"}]}
```

Only the principal attested to the cardholder-data environment with
`api:detokenize` gets the PAN; the display principal gets the last four
and the brand, which is all a statement needs; the checkout principal,
which may tokenise and look up, gets nothing back.

**Keyring, for the person.** Every profile row's names, birth date and
address are encrypted under the customer's own key; Keyring holds one
subject per customer and a sighting for every dataset the customer's
data landed in. That is what makes an erasure possible: destroy one
person's key and their data, wherever it was copied, is ciphertext with
no key — the copy need not be found.

After day 1's profile snapshot Keyring held 10,000,000 subjects and
10,000,000 sightings; after the branch master, sixty more, the branches
whose managers' names are encrypted under the branch's key. Every one of
the three days added its sightings, in every cloud the day landed in.

**An erasure.** On day 3 a deletion request arrived for customer 97, and
the custodian acted on it with the operator's own tool, which writes its
attestation before it reports success:

```
$ keyring-custodian status -subject customer:97
customer:97: live — operational key available
  seen in customer-profile-kyc

$ keyring-custodian erase -subject customer:97 -reason "deletion request DR-2026-0903-097" -requested 2026-09-03
customer:97: erased
  across customer-profile-kyc
  1 key(s) destroyed: dek-8UuTS6Nd2hfh
  actioned in 4 of 30 days — within the statutory window
  evidence: evidence/keyring/erasure/erase-customer_97-20260907T233955.265Z.json

$ keyring-custodian status -subject customer:97
customer:97: erased — operational key destroyed at 2026-09-07T23:39:55Z
  seen in customer-profile-kyc
```

Nothing was searched for and nothing was deleted. Customer 97's rows are
still in three bronze partitions, in the dimension's history, and in all
three clouds — and the names, birth date and address in them are
ciphertext whose key no longer exists. That is what per-customer
encryption buys: an erasure that does not depend on finding every copy.

The attestation is the record, and it is machine-checkable rather than a
screenshot: the identities covered, the datasets affected, the keys
destroyed, when the request arrived and when it was actioned against the
statutory window, and how long until the destruction is in force in every
vault process.

```json
"compliance": { "requested_at": "2026-09-03T00:00:00Z", "actioned_at": "2026-09-07T23:39:55Z",
                "elapsed_days": 4, "window_days": 30, "within_window": true, "measured": true },
"datasets_affected": [ "customer-profile-kyc" ],
"keys_destroyed": [ "dek-8UuTS6Nd2hfh" ],
"retained": { "under_hold": false, "note": "No copy is retained. The key existed only under the operational KEK." }
```

**An erasure holds against the next snapshot.** The day's profile snapshot
was run again while the system of record still carried customer 97.
Keyring refused to encrypt for an erased subject and the ingestion stopped
at the first such column, three seconds in, before a row was written:

```
extract: tokenize: column FIRST_NAME: keyring: subject customer:97 was erased at 2026-09-07T23:39:55Z
```

The system of record then deleted the customer, the day was run again and
landed 9,999,999 rows, and the dimension closed customer 97's version by
absence. An erasure that the next feed could undo would be no erasure.

## 14. Lineage and metrics

Every snook-run ingestion emits OpenLineage to Marquez, and the run's
nominal window is its business day, so Marquez lists a feed read after
midnight under the day it was for.

![Marquez: raw.customer_profile](evidence/lineage/marquez-lineage-raw.customer_profile.png)

![Marquez: raw.card_txn](evidence/lineage/marquez-lineage-raw.card_txn.png)

snook-run pushes its metrics to the Pushgateway at the end of every run
and snook-etl at the end of every pipeline; Grafana has a dashboard for
each.

![Grafana: snook platform](evidence/observability/grafana-snook-platform.png)

![Grafana: snooketl pipelines](evidence/observability/grafana-snooketl-pipelines.png)

![Tempo: a snook-run trace](evidence/observability/tempo-trace-snook-run.png)

## 15. The estate, and what it cost

The estate moves between its phases every day, every transition but the
first of each day released by the work that needed it completing. Phase 2
(Oracle and Keyring) for the profile snapshot, phase 3 (Custody) for the
card feed, phase 4 (the branch Postgres and the broker) for the branch
master and the stream, phase 5 (the constant plane alone) at the close.

| Day | Operator actions | Runs released by dependencies | ETL ran on |
|---|---|---|---|
| 1 | 7 (phase 2, the Oracle load, the branch seed, four control files) | 8 | EKS |
| 2 | 6 (phase 2, the day's source changes, four control files) | 8 | GKE |
| 3 | 6 (phase 2, the day's source changes, four control files) | 8 | AKS |

Day 2, from its first control file to phase 5, took 25 minutes 30 seconds.
The operator's part of a day is starting it, applying the source changes
and dropping four files; the platform's part is the rest, on whichever
cloud the day belongs to.

![The jobs page, with the stream](evidence/raaga/jobs-graph-stream.png)

**What it costs to run.** The demo's IAM user cannot read the account's
bill, so these are list prices against the resources the run used, to be
checked against each cloud's own cost tooling.

| Line | What it is | Estimate |
|---|---|---|
| Three control planes | EKS, GKE Autopilot and AKS, about $0.10/h each while they exist | about $0.30/h, ended by deleting the clusters |
| Compute | two `m7i-flex.large` on EKS at about $0.096/h each; GKE Autopilot billed per pod request; one AKS node | a few tens of cents an hour while a day is running |
| Storage | the lake held in three clouds, roughly 5 GB per cloud after three days, at $0.02–$0.03 per GB-month | cents a month per cloud |
| Ingestion egress | the day's protected shards pushed from this machine to three clouds — about 1.5 GB a day, three times | uplink only; the clouds do not charge for ingress |
| Replication egress | the day's silver and gold out of the primary to two replicas — about 1.25 GB to each, so 2.5 GB a day | about $0.20–$0.25 a day at $0.08–$0.09 per GB |

Replication egress is the only line that scales with the data, and the
section on the replicas explains what governs it. Everything else is
either fixed or trivial at this size; the clusters are the expensive part
and only while they are up.
