# The Protected Data Plane: A Retail Bank Running Eleven Business Days On Premises and Across Three Clouds

A retail bank's data platform, built from nothing and run for eleven
business days. PCI tokenization and customer-level encryption happen
during ingestion, before a row lands anywhere; the sources stay on
premises and push the protected data to the cloud; ingestion lands in
three clouds at the same time, AWS, Google Cloud and Azure; disaster
recovery of the ETL runs on a different cloud provider; the workload is
swapped to that provider for a day and switched back. Every contract was authored in the snook UI, every pipeline in the
snooketl editor, every step driven by Raaga, and every claim below backed
by a screenshot, a run manifest or a probe of the tables.

## What you will see

1. **The platform assembled, from nothing** (1 to 4). The estate comes up,
   four contracts are composed in the authoring UI without a line typed by
   hand, four pipelines are drawn in the editor, and Raaga's graph shows
   the jobs and what waits on what.
2. **Three business days** (5 to 7). A control file releases each
   ingestion and names the day; ten million customer rows, two million
   card transactions and the branch master land as the day's partitions,
   the dimension closes and opens the versions that changed, and the gold
   tables own one day each. The numbers are read back after every day.
3. **PCI tokenization and customer-level encryption during ingestion,
   before landing on any cloud** (2, 5 to 7, 13). The card number is
   tokenized through Custody and the person's names, birth date and address
   are encrypted under the customer's own key through Keyring, inside the
   extract stream, so no clear value reaches a disk, a
   lake or a cloud; what each service did is on the record with evidence
   a reader can check.
4. **The sources change under a running platform** (8). A column
   arrives, a column is renamed, the contracts are edited in the UI, and
   day 4 lands without a rebuild.
5. **A fifth source, a Kafka stream** (9). A topic is read as a
   bounded daily window that starts where the previous one stopped.
6. **On premises, push based** (11, 11b). The sources stay where
   they are and nothing in the cloud reaches into the premises: the
   extract runs beside the sources, protects the data, pushes the day's
   shards up the uplink to the cloud's landing prefix and commits them
   through the cloud's catalog, with the control plane on EKS releasing
   the work and this machine's agent connecting outbound only.
7. **Ingestion to multiple clouds at the same time** (10, 11c, 11g).
   One load commits the same files into every catalog it is given: two
   catalogs on one machine, then S3 with Glue and GCS with BigLake in a
   single commit, then a third, ADLS with Apache Polaris, on every
   ingestion of days 10 and 11 — with a Vault for every credential and no
   secret in a contract, an argument or a log.
8. **The same pipelines in the cloud** (11, 11b). The lake on S3
   under Glue with nothing changed in the pipelines; the ETL in a pod on
   EKS beside the lake.
9. **Disaster recovery of the ETL on a different cloud provider** (11d, 11e).
   Artio DR replicates the whole lake, every snapshot of every table, from
   AWS to Google Cloud in ten and a half minutes; the same pipelines run
   on GKE against BigLake, the catalog's name the only change, and the
   gold comes out identical to the cent: the ETL can run on the other
   provider, which the switch in the next item relies on.
10. **Workload swap, and the switch back** (11f, 11g). Three days
   with the primary cloud moving from AWS to GCP and back, then two more
   with Azure joining: the ETL runs where the primary is, only the day's
   delta crosses in whichever direction the day needs, and every cloud
   reads the same tables at the end.
11. **The record** (12 to 15). What a reader sees in the tables,
   lineage and metrics, and what the estate cost.

Each section says what happens and ends with what a reader can check.
Every number was measured on the run it describes; nothing is projected.
For the argument alone, read this page, one of the days, and items 6 to
10; the rest is the record, and it is long because it is complete.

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

## 4. Raaga's graph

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

## 5. Day 1

The operator's part of day 1: phase 2, the Oracle table itself (day 1
only), three control files, and the branch table's seed (day 1 only).
Everything between is Raaga's.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | Oracle and Keyring up | 12 s |
| ingest-customer-profile | `customer_profile_2026-09-01.ctl` | 10,000,000 rows → `raw.customer_profile`, partition 2026-09-01; five names, birth date and address encrypted per customer, SSN and ID document format-preserved, email pseudonymised, phones and postal code masked | 445 s |
| etl-customer-dim-scd2 | the ingestion completing | 10,000,000 versions opened on 2026-09-01 | 104 s |
| estate-phase-3 | the SCD2 build completing | Custody built and up | 122 s |
| ingest-card-txn | `card_txn_2026-09-01.ctl` | 2,000,000 rows → `raw.card_txn`, partition 2026-09-01; every PAN a Custody token | 67 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,545,810 customers with activity | 14 s |
| estate-phase-4 | the card feed completing | branch Postgres up | 17 s |
| ingest-branch | `branch_2026-09-01.ctl` | 60 rows → `raw.branch`, partition 2026-09-01; the manager's name encrypted, email pseudonymised, phone masked | 1 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 5 s |
| estate-phase-5 | both gold jobs completing | the constant plane alone | 5 s |

After the profile snapshot, Keyring held 10,000,000 subjects and
10,000,000 sightings, and knew this about one of them:

```
customer:97: live — operational key available
  seen in customer-profile-kyc
```

After the card feed, Custody's vault held 1,171,542 PANs — the distinct
cards behind the day's 2,000,000 transactions — each represented in the
feed by its token.

## 6. Day 2

Two operator actions — phase 2 and the day's source changes — and three
control files. Nothing else was typed; every ETL and every estate move
was released by its dependencies completing, with the business day
inherited from the ingestion that started it.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 18 s |
| oracle-day-changes | the operator, `business_date=2026-09-02` | 100,000 profiles moved, changed segment or closed in Oracle | 37 s |
| ingest-customer-profile | `customer_profile_2026-09-02.ctl` | 10,000,000 rows → partition 2026-09-02, every protection applied again | 349 s |
| etl-customer-dim-scd2 | the ingestion completing | 9,906,740 unchanged; 93,260 versions closed on 2026-09-02 and reopened; 186,520 rows written | 134 s |
| estate-phase-3 | the SCD2 build completing | | 24 s |
| ingest-card-txn | `card_txn_2026-09-02.ctl` | 2,000,000 rows → partition 2026-09-02, PANs tokenised | 61 s |
| estate-phase-4 | the card feed completing | | 26 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | the day's customers with activity, segments as the dimension now has them | 15 s |
| ingest-branch | `branch_2026-09-02.ctl` | 60 rows → partition 2026-09-02 | 3 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 6 s |
| estate-phase-5 | both gold jobs completing | | 5 s |

Oracle stamped 100,000 profiles as updated; the dimension opened a
version for exactly those whose tracked columns differed and left the
rest alone. From the first control file to the estate closed: eleven
and a half minutes.

![Runs: day 2](evidence/raaga/runs-day2.png)

## 7. Day 3

The same two operator actions and three control files.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 20 s |
| oracle-day-changes | the operator, `business_date=2026-09-03` | 100,000 profiles changed | 36 s |
| ingest-customer-profile | `customer_profile_2026-09-03.ctl` | 10,000,000 rows → partition 2026-09-03 | 340 s |
| etl-customer-dim-scd2 | the ingestion completing | 9,906,712 unchanged; 93,288 versions closed on 2026-09-03 and reopened | 114 s |
| estate-phase-3 | the SCD2 build completing | | 30 s |
| ingest-card-txn | `card_txn_2026-09-03.ctl` | 2,000,000 rows → partition 2026-09-03 | 55 s |
| estate-phase-4 | the card feed completing | | 26 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,546,292 customers with activity | 14 s |
| ingest-branch | `branch_2026-09-03.ctl` | 60 rows → partition 2026-09-03 | 3 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 5 s |
| estate-phase-5 | both gold jobs completing | | 4 s |

## 8. Day 4: the sources change, the contracts are edited

A source does not keep its shape. On day 4 the KYC table gained a column
the business wanted (`LOYALTY_TIER`) and lost one nobody downstream used
(`PREFERRED_LANG`); the card feed arrived on its second copybook,
`REF-CODE-20` retired and `AUTH-CHANNEL` added after `CHANNEL`. Both are
ordinary source events, and both contracts were edited where they were
authored: opened from *Open existing*, the source read again, the
classifier run over the new columns, the destination's schema evolution
set to *add missing columns*, validated and written again. Nothing was
authored from scratch, and every decision made on day 1 stood.

![day 4: the profile decisions after re-classification](evidence/ui/customer-profile-kyc-day4/06-decisions.png)

![day 4: the card feed read on its second copybook](evidence/ui/card-txn-day4/04-schema-read.png)

The contracts are the same two files, one per source, with their history
in git; the diff of each is the source change and nothing else:

    $ git diff HEAD~1 -- contracts/customer-profile-kyc.yaml | grep '^[-+]'
    -  - name: PREFERRED_LANG
    +  - name: LOYALTY_TIER
    +  schema_evolution: add

    $ git diff HEAD~1 -- contracts/card-txn.yaml | grep '^[-+]'
    -  copybook: …/card_txn.cpy
    +  copybook: …/card_txn_v2.cpy
    +  - name: auth_channel
    -  - name: ref_code_20
    +  schema_evolution: add

The day then ran as every day does: the same operator actions and the
same three control files.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 17 s |
| oracle-day-changes | the operator, `business_date=2026-09-04` | 100,000 profiles changed | 28 s |
| oracle-schema-change | the operator | `ADD loyalty_tier`, `DROP COLUMN preferred_lang` | 111 s |
| ingest-customer-profile | `customer_profile_2026-09-04.ctl` | 9,999,999 rows → partition 2026-09-04; `LOYALTY_TIER` added to the table | 336 s |
| etl-customer-dim-scd2 | the ingestion completing | 9,906,668 unchanged; 93,332 versions closed and reopened; the deleted customer closed by absence | 139 s |
| estate-phase-3 | the SCD2 build completing | | 26 s |
| ingest-card-txn | `card_txn_2026-09-04.ctl` | 2,000,000 rows → partition 2026-09-04; `auth_channel` added to the table | 48 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,545,656 customers with activity | 14 s |
| estate-phase-4 | the card feed completing | | 20 s |
| ingest-branch | `branch_2026-09-04.ctl` | 60 rows → partition 2026-09-04 | 1 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 4 s |
| estate-phase-5 | both gold jobs completing | | 4 s |

**What schema evolution left behind.** The catalog's record, and a probe
that reads every partition for the columns that changed:

```
raw.customer_profile: schemas [0, 1] -> current 1 | partitioned by ['business_date']
  schema 0 had 51 columns; current has 52 | added: ['LOYALTY_TIER'] | kept: ['PREFERRED_LANG']
  name mapping covers every column: True
raw.card_txn: schemas [0, 1] -> current 1 | partitioned by ['business_date']
  schema 0 had 101 columns; current has 102 | added: ['auth_channel'] | kept: ['ref_code_20']
  name mapping covers every column: True
```

| business_date | profile_rows | preferred_lang_present | loyalty_tier_present | card_rows | ref_code_20_present | auth_channel_present |
|---|---|---|---|---|---|---|
| 2026-09-01 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-02 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-03 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-04 | 9999999 | 0 | 9999999 | 2000000 | 0 | 2000000 |

![schema evolution](evidence/tables/table-probe.schema_evolution.png)

The new columns are populated on the partition that brought them and null
before it; the retired columns are kept, populated up to day 3 and null on
day 4. Nothing downstream was told: the SCD2 build, the gold tables and
every probe read the same tables as before, and the contract that changed
is the only file that changed.

## 9. A fifth source: a Kafka stream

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

**The stream's four days.** The stream joined after day 4, so its four
days were caught up back to back: a day's events produced, the day's
control file dropped, the window read. Each window began exactly where
the previous one ended, on every partition — the offsets are in the
extract manifests — and each held the day's million events and no other
day's. The gold table for a caught-up day was requested by the operator
with its `business_date`, since the dimension had not moved since the
previous window; from day 5 the ingestion completing releases it.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| ingest-customer-events | `customer_events_2026-09-01.ctl` | 1,000,000 messages → partition 2026-09-01; `raw.customer_event` created, partitioned by the day | 61 s |
| etl-digital-engagement | the operator, `business_date=2026-09-01` | 15 segment×channel rows for the day | 7 s |
| ingest-customer-events | `customer_events_2026-09-02.ctl` | 1,000,000 messages → partition 2026-09-02, from the offsets the first window ended at | 61 s |
| etl-digital-engagement | the operator, `business_date=2026-09-02` | | 7 s |
| ingest-customer-events | `customer_events_2026-09-03.ctl` | 1,000,000 messages → partition 2026-09-03 | 60 s |
| etl-digital-engagement | the operator, `business_date=2026-09-03` | | 6 s |
| ingest-customer-events | `customer_events_2026-09-04.ctl` | 1,000,000 messages → partition 2026-09-04 | 60 s |
| etl-digital-engagement | the operator, `business_date=2026-09-04` | | 6 s |
| estate-phase-5 | the operator | | 5 s |

```
# raw.customer_event: the four windows, as the extract manifests recorded them (offsets first..last, last exclusive)
20260904T165746 rows ? | offsets p0:0-166298 p1:0-166850 p2:0-165880 p3:0-166936 p4:0-167446 p5:0-166590
20260904T165939 rows ? | offsets p0:166298-332735 p1:166850-333310 p2:165880-332534 p3:166936-333904 p4:167446-334272 p5:166590-333245
20260904T170131 rows ? | offsets p0:332735-499163 p1:333310-499765 p2:332534-499713 p3:333904-500186 p4:334272-501237 p5:333245-499936
20260904T170324 rows ? | offsets p0:499163-665717 p1:499765-666469 p2:499713-666058 p3:500186-667105 p4:501237-668165 p5:499936-666486
```

![Runs: the stream's four days](evidence/raaga/runs-stream.png)

**What a reader sees.** The windows, one per business day, and the first
and last event each holds (`probe_stream_windows`):

| business_date | events | first_event_ts | last_event_ts |
|---|---|---|---|
| 2026-09-01 | 1000000 | 2026-09-01T00:00:00Z | 2026-09-01T23:59:59Z |
| 2026-09-02 | 1000000 | 2026-09-02T00:00:00Z | 2026-09-02T23:59:59Z |
| 2026-09-03 | 1000000 | 2026-09-03T00:00:00Z | 2026-09-03T23:59:59Z |
| 2026-09-04 | 1000000 | 2026-09-04T00:00:00Z | 2026-09-04T23:59:59Z |

![stream windows](evidence/tables/table-probe.stream_windows.png)

The stream's table for day 4 (`probe_customer_event`): the email, device
and session pseudonymised, the IP address masked to its last three
digits, the customer id in the clear for the join, the business day a
column:

![raw.customer_event, day 4](evidence/tables/table-probe.customer_event.png)

The gold table, one day per run (`probe_digital_days`): a million events
a day over fifteen segment-and-channel rows, the failures and the
payments counted:

| business_date | segment_channel_rows | events | failed_events | payments | payment_cents |
|---|---|---|---|---|---|
| 2026-09-01 | 15 | 1000000 | 299457 | 99731 | 12471890065 |
| 2026-09-02 | 15 | 1000000 | 299352 | 100112 | 12595044052 |
| 2026-09-03 | 15 | 1000000 | 299851 | 100186 | 12583946334 |
| 2026-09-04 | 15 | 1000000 | 300977 | 99509 | 12475029486 |

![digital engagement by day](evidence/tables/table-probe.digital_days.png)

## 10. One load, several catalogs — and a Vault for every credential

The cloud runs land the same day on five targets at once. Two things
make that a record rather than a claim, and both are proven here first,
against a second local catalog over a second bucket.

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

The branch feed then ran through Raaga as on any day:

```
snook-extract: 60 rows -> …/branch-lookup-20260904T221730.parquet
snook-load: pushed 1 file(s) to s3://warehouse/landed/branch
snook-load: replaced partition business_date=2026-09-04 of raw.branch
snook-load: branch-lookup-20260904T221730.parquet already at s3://warehouse-b/landed/branch/…, not pushed again
snook-load: replaced partition business_date=2026-09-04 of raw.branch
```

One read, two buckets, two catalogs, one digest; the second catalog was
told about the copy the extract had already written and nothing was
uploaded twice. Both catalogs hold `raw.branch` partitioned by the
business day with the same classification on its columns.

**A Vault for every credential.** Every credential the platform reads
lives in a HashiCorp Vault in the estate: one policy over the platform's
paths, an AppRole for each tool, the ids on disk at mode 600 and never
printed. A contract carries a reference — `vault:secret/data/snook/branch#dsn`
— and the run resolves it; the authoring UI takes the reference in the
connection form and never a value. The AppRole reads its policy's paths
and is refused outside them; the Vault survives a restart with its
secrets intact.

## 11. The same days, on AWS

The estate started from nothing, the same sources rebuilt, the five
contracts re-pointed in the snook UI at the Glue Data Catalog with their
landing on a bucket, the four pipelines re-pointed in the snooketl editor
at the same catalog — one field per block — and the days run from the
same control files, Raaga releasing every step. The credentials came from
the account into the estate's Vault and appear in no file.

| Day | Profile snapshot to S3 | Dimension on Glue | What the dimension found |
|---|---|---|---|
| 1 | 559 s | 238 s | 10,000,000 versions opened |
| 2 | 582 s | 314 s | 93,260 versions closed and reopened |
| 3 | 609 s | 438 s | 93,288 |
| 4 | 598 s | 430 s | 93,331; `LOYALTY_TIER` added to the profile table and `auth_channel` to the card table through Glue |

The profile snapshot took about 600 s a day against 340 to 445 s locally,
which is the upload; the dimension build 240 to 440 s against 105 to
146 s, which is reading 4.7 GB back from S3. Nothing else moved: the
same reading on every day.

![Runs: the four days on AWS](evidence/cloud/runs-cloud.png)

**What a reader sees, on Glue.** The same probes, run against the cloud
catalog.

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-01 | 2000000 | 10000000 | 60 |
| 2026-09-02 | 2000000 | 10000000 | 60 |
| 2026-09-03 | 2000000 | 10000000 | 60 |
| 2026-09-04 | 2000000 | 10000000 | 60 |

| business_date | profile_rows | preferred_lang_present | loyalty_tier_present | card_rows | ref_code_20_present | auth_channel_present |
|---|---|---|---|---|---|---|
| 2026-09-01 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-02 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-03 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-04 | 10000000 | 0 | 10000000 | 2000000 | 0 | 2000000 |

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-01 | 1545810 | 2284592795.559859 | 60 | 1958543818.3499994 |
| 2026-09-02 | 1545443 | 2288165193.52988 | 60 | 1961550419.3999996 |
| 2026-09-03 | 1546292 | 2286948260.7399516 | 60 | 1960806976.3399994 |
| 2026-09-04 | 1545656 | 2286325035.6500955 | 60 | 1960179625.6600006 |

![gold days on Glue](evidence/cloud/tables/table-probe.gold_days.png)

| business_date | events | first_event_ts | last_event_ts |
|---|---|---|---|
| 2026-09-01 | 1000000 | 2026-09-01T00:00:00Z | 2026-09-01T23:59:59Z |
| 2026-09-02 | 1000000 | 2026-09-02T00:00:00Z | 2026-09-02T23:59:59Z |
| 2026-09-03 | 1000000 | 2026-09-03T00:00:00Z | 2026-09-03T23:59:59Z |
| 2026-09-04 | 1000000 | 2026-09-04T00:00:00Z | 2026-09-04T23:59:59Z |

Set the gold table's four rows beside the local lake's in the section
above: every value is the same to the cent. The dimension's version
counts are the same. The bronze partitions are the same. Two lakes, on
two kinds of catalog, in two places, from one set of contracts and one
set of pipelines — and the only thing that changed hands to move between
them was the catalog's name.

## 11b. The control plane in the cloud, the work in a pod

The next pass moves Raaga itself. The master, its scheduler, its
outcome consumer and its bus run on an EKS cluster of two small nodes,
the master's state in the cluster's own Postgres, the images built for
x86 and pushed to the account's registry. Two agents report to it. The
cluster's agent carries snooketl in its image and reaches the lake
through an EKS Pod Identity association on its service account: no key
in the cluster, no OIDC provider. The laptop's agent connects outbound
through two port forwards and serves the environment where the
sources, the estate and the ingestion still live. The four ETL jobs
were re-registered with one environment variable changed; nothing in a
pipeline changed.

![the three environments, and who serves each](evidence/cloud/eks/raaga-03-environments.png)

**Day 5**, from the same control files, with a fifth day of changes in
Oracle and a fifth card feed on the second copybook. The master on EKS
released every step: the estate and the ingestion ran on the laptop,
the four ETL jobs ran in the pod.

| Started | Run | Environment | What it did | Wall |
|---|---|---|---|---|
| 13:56 | estate-phase-2 | platform-demo | Oracle and Keyring up | 23 s |
| 13:59 | oracle-day-changes | platform-demo | 100,000 profiles changed for 2026-09-05 | 26 s |
| 13:59 | ingest-customer-profile | platform-demo | 10,000,000 rows → `raw.customer_profile` on S3, partition 2026-09-05 | 593 s |
| 15:32 | etl-customer-dim-scd2 | **aws-eks** | 10,000,000 rows read from S3; 93,297 versions closed, 186,594 rows written to `silver.customer_dim`; 5.2 GB spilled to the pod's scratch space | 174 s |
| 15:35 | estate-phase-3 | platform-demo | | 14 s |
| 15:36 | ingest-card-txn | platform-demo | 2,000,000 rows → `raw.card_txn`, PANs tokenised | 86 s |
| 15:37 | etl-customer-txn-summary | **aws-eks** | the day's card activity per customer | 60 s |
| 15:37 | estate-phase-4 | platform-demo | Postgres, Kafka up | 21 s |
| 15:38 | ingest-customer-events | platform-demo | 1,000,000 messages → `raw.customer_event` | 65 s |
| 15:38 | ingest-branch | platform-demo | 60 rows → `raw.branch` | 4 s |
| 15:39 | etl-branch-performance | **aws-eks** | 60 branches | 23 s |
| 15:40 | etl-digital-engagement | **aws-eks** | 15 segment×channel rows | 34 s |
| 15:40 | estate-phase-5 | platform-demo | | 7 s |

![the runs page: one master, two environments](evidence/cloud/eks/raaga-05-runs.png)

The pod's own log of each run begins with the line the runner prints —
`snook-etl on raaga-agent-5d8489cbdb-tx262 in environment aws-eks:
customer_dim_scd2 --param business_date=2026-09-05 …` — and the agent
ships it to the master.

A pod has a memory limit where a laptop has room, and the day's SCD2
build over ten million rows met it. The engine now does what a join
engine does: both sides of a history merge stream to disk partitioned by
key, one partition is merged at a time, and the result streams back into
the table. Memory follows the run's `-memory` setting, not the size of
the day, on a laptop as much as in a pod.

**What a reader sees, after day 5.** The same probes as the section below, run
from this machine against Glue (`evidence/cloud/tables/`). The bronze
tables carry five partitions of the same sizes; the dimension's versions
by the day they started, 93,297 of them opened on day 5 and as many day-1
versions closed:

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-01 | false | false | 373176 |
| 2026-09-01 | true | false | 9626824 |
| 2026-09-02 | true | false | 93260 |
| 2026-09-03 | true | false | 93288 |
| 2026-09-04 | true | false | 93331 |
| 2026-09-05 | true | false | 93297 |

![silver versions on Glue, after day 5](evidence/cloud/tables/table-probe.silver_versions.png)

The gold table's fifth row, built in the pod, beside the four built on
this machine:

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-01 | 1545810 | 2284592795.559859 | 60 | 1958543818.3499994 |
| 2026-09-02 | 1545443 | 2288165193.52988 | 60 | 1961550419.3999996 |
| 2026-09-03 | 1546292 | 2286948260.7399516 | 60 | 1960806976.3399994 |
| 2026-09-04 | 1545656 | 2286325035.6500955 | 60 | 1960179625.6600006 |
| 2026-09-05 | 1546333 | 2286265654.979978 | 60 | 1960018871.0600004 |

![gold days on Glue, after day 5](evidence/cloud/tables/table-probe.gold_days.png)

The stream's fifth window, a day's million events and no other day's;
the digital engagement table's fifth day, 300,187 failed events and
100,150 payments; and the schema probe, which finds `LOYALTY_TIER` and
`AUTH_CHANNEL` on days 4 and 5 and their retired predecessors on days 1
to 3 (`evidence/cloud/tables/`).

Nothing about the lake knows where the job ran. The pod wrote the fifth
day into the same tables, through the same catalog, under the same
contract, as the laptop wrote the first four; the only record of the
move is Raaga's, which names the environment on every run.

## 11c. One load, two clouds

The seventh pass adds a second cloud without adding a second pipeline.
A GCP project was set up from Cloud Shell the way the AWS account was —
a bucket, a BigLake metastore catalog with an Iceberg REST endpoint, a
service account with the least roles that work, its key into the estate's
Vault as one line — and the pre-checks from this machine passed every
step the first time they were reached (`evidence/cloud/gcp-prechecks.txt`):
the loader created a partitioned table through BigLake, refused a
replayed manifest, replaced a partition and evolved a schema; snooketl
read it back from a catalogs file of references. BigLake became a
catalog provider in every tool on the way.

Then the four contracts were edited in the snook UI, opened from *Open
existing*: under *Also write to*, the GCS mirror; under *Add
catalog*, `gcp-biglake` over that mirror. Nothing else changed. The
contracts now say what the description had promised since day 1: every
shard is also written to a second bucket, and the second catalog is told.

![the profile contract's destination: a second location, a second catalog](evidence/ui/customer-profile-kyc-gcp/09-mirrors-and-catalogs.png)

**Day 6**, from the same control files, under the master on EKS. Each
ingestion ran once, on this machine, and landed twice: shards to S3 and
to GCS in the same pass, one commit into Glue and one into BigLake, two
ingest manifests per run (`evidence/multi/day6-two-clouds.txt`). The
four ETL jobs ran in the EKS pod against Glue, as on day 5 — the ETL runs
where the lake it reads is, and GCP's lake gets its own ETL on GKE, next.

| Started | Run | Environment | What it did | Wall |
|---|---|---|---|---|
| 17:11 | estate-phase-2 | platform-demo | Oracle and Keyring up | 18 s |
| 17:12 | oracle-day-changes | platform-demo | 100,000 profiles changed for 2026-09-06 | 37 s |
| 17:18 | ingest-customer-profile | platform-demo | 10,000,000 rows → `raw.customer_profile`: 33 shards to S3 **and** GCS, partition 2026-09-06 committed in Glue **and** in BigLake | 698 s |
| 17:30 | etl-customer-dim-scd2 | **aws-eks** | 93,350 versions closed and opened on Glue, in the pod | 170 s |
| 17:33 | estate-phase-3 | platform-demo | | 13 s |
| 17:34 | ingest-card-txn | platform-demo | 2,000,000 rows → `raw.card_txn`, both lakes, both catalogs | 129 s |
| 17:36 | etl-customer-txn-summary | **aws-eks** | 1,545,871 customers with activity | 59 s |
| 17:36 | estate-phase-4 | platform-demo | Postgres, Kafka up | 22 s |
| 17:42 | ingest-branch | platform-demo | 60 rows → `raw.branch`, both lakes, both catalogs | 25 s |
| 17:42 | ingest-customer-events | platform-demo | 1,000,000 messages → `raw.customer_event`, both lakes, both catalogs | 76 s |
| 17:43 | etl-branch-performance | **aws-eks** | 60 branches | 27 s |
| 17:44 | etl-digital-engagement | **aws-eks** | 15 segment×channel rows | 33 s |
| 17:45 | estate-phase-5 | platform-demo | | 7 s |

![the runs page after day 6](evidence/cloud/eks-day6/raaga-05-runs.png)

The profile snapshot took 698 s against 593 s on day 5: the second
uplink, 4.4 GB to GCS at 16 MB/s, overlapped with the first and cost
about a hundred seconds; BigLake's commit took 16 s after Glue's. The
bronze on BigLake, probed from this machine (`evidence/cloud/gcp/tables/`):

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-06 | 2000000 | 10000000 | 60 |

![bronze partitions on BigLake](evidence/cloud/gcp/tables/table-probe.bronze_partitions.png)

and the stream's window on BigLake, a day's million events and no
other day's. On Glue, day 6 is the sixth row of every table — 93,350
versions opened, 1,545,871 customers with activity, net 1,959,443,813.26
— the tables in the section below refreshed (`evidence/cloud/tables/`).

What this pass shows is the shape of the multi-cloud argument, not its
end. The contract is the unit of multi-cloud: a destination with two
catalogs is one edit in the UI, and the run that follows lands in both
lakes as one transaction of the operator's intent, two of the catalogs'.
The compute is not the unit: it belongs where the lake is, which is why
GCP's silver and gold wait for the agent on GKE rather than being written
from the EKS pod across clouds.

## 11d. The same pipelines on GKE, the catalog's name changed

The eighth pass runs day 6's ETL a second time, in GCP, against the
bronze that day 6's ingestion had already put there. Nothing about the
pipelines changed except the catalog they name. The four were opened in
the snooketl editor, each block's and each target's catalog set to
`gcp-biglake`, saved, and kept beside the Glue ones (`etl/gke/`); the
diff of each is the catalog's name and nothing else:

    $ diff etl/customer_dim_scd2.pipeline.json etl/gke/customer_dim_scd2.pipeline.json
    10c10
    <           "catalog": "aws-glue",
    ---
    >           "catalog": "gcp-biglake",
    94c94
    <         "catalog": "aws-glue",
    ---
    >         "catalog": "gcp-biglake",

The compute went where the lake is. A GKE Autopilot cluster from Cloud
Shell; a third Raaga agent, `gke-agent`, in it, serving the environment
`gcp-gke` under the *same master on EKS* — it joins the bus over a public
address the EKS cluster now exposes — and reaching BigLake
and the bucket through Workload Identity, its Kubernetes service account
bound to the demo's Google service account, no key in the cluster. The
agent's image is the EKS one built again for its cloud: the same
snook-etl, the same runner, `SNOOK_CLOUD=gke` choosing the re-pointed
pipelines and the GKE catalogs file, which names the catalog by kind and
carries no credential at all. This machine has no gcloud: the deploy
script mints a token from the key in Vault, reads the cluster's address
from the GKE API into a kubeconfig of its own, and pushes the image with
the key as the registry password. The ETL jobs were registered a second
time, as `<job>-gcp` in `gcp-gke`, depending on the same ingestion jobs.

![three environments, three agents, one master](evidence/cloud/gke/raaga-03-environments.png)

**The runs.** The first dimension build reached the pod and was evicted
twice — Autopilot gives a pod one gigabyte of scratch unless it asks for
more, and the streamed merge spills five — then ran; the
scheduler released the three other jobs the moment their inputs were
complete, together, into one pod, which was killed; one job
at a time per pod since, the rest ran in turn.

| Started | Run | Environment | What it did | Wall |
|---|---|---|---|---|
| 18:08 | etl-customer-dim-scd2-gcp | **gcp-gke** | 10,000,000 versions opened in `silver.customer_dim` on BigLake, merge-on-read | 786 s |
| 18:08 | etl-branch-performance-gcp | **gcp-gke** | 60 branches, the first gold table a pod in GCP wrote | 51 s |
| 18:43 | etl-customer-txn-summary-gcp | **gcp-gke** | 1,545,871 customers with activity | 60 s |
| 18:44 | etl-digital-engagement-gcp | **gcp-gke** | 15 segment×channel rows | 29 s |

![the runs page: three environments](evidence/cloud/gke-day6/raaga-05-runs.png)

**The answer.** Day 6's gold on BigLake, built by a pod in GCP from the
bronze the ingestion landed there, beside day 6's gold on Glue, built by
a pod in AWS from the bronze it landed there
(`evidence/cloud/gcp/tables/`, `evidence/cloud/tables/`):

| lake | business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|---|
| Glue, from EKS | 2026-09-06 | 1545871 | 2286154371.630044 | 60 | 1959443813.26 |
| BigLake, from GKE | 2026-09-06 | 1545871 | 2286154371.630044 | 60 | 1959443813.26 |

| lake | business_date | segment_channel_rows | events | failed_events | payments | payment_cents |
|---|---|---|---|---|---|---|
| Glue, from EKS | 2026-09-06 | 15 | 1000000 | 300213 | 99794 | 12530344834 |
| BigLake, from GKE | 2026-09-06 | 15 | 1000000 | 300213 | 99794 | 12530344834 |

![gold days on BigLake](evidence/cloud/gcp/tables/table-probe.gold_days.png)

Every value the same, to the cent, from one set of contracts, one set of
pipelines whose only difference is a name, two clouds' compute, two
clouds' catalogs. That is the platform-agnostic claim as a record: the
CDO who holds these two tables can move the work to whichever cloud
offers the better terms, and the answer does not change.

## 11e. The asynchronous shape: the lake replicated from AWS to GCP

The ninth pass is the other way to keep two clouds in step. Day 6 showed
the synchronous shape — one load, two commits, the writer paying for both
clouds. Artio DR is the asynchronous one: a primary lake, replicas that
trail it by the time the link takes, nothing changed in the jobs that
write. Artio DR mirrors Hadoop clusters from their change events rather
than from scans; an Iceberg lake carries its own change events in its
metadata — every snapshot names the manifests and every manifest names
the data files it added or removed — so the same principle needed a new
source and a new sink, not a new product.

`artio-drd iceberg` walks every Iceberg table of the source catalog:
for each snapshot the replica lacks, in order, its manifests and manifest
list are rewritten from the source bucket's locations to the target's and
its data files copied when the target does not already hold them; then
the table is registered in the target catalog from the rewritten metadata,
or the new snapshots committed to it. The source here is Glue over S3,
read with a SigV4 signer; the target is BigLake over GCS, written with a
Google token; the credentials come from the estate's Vault through the
same environment file as every other run (`cloud/artio/iceberg.yaml`,
`cloud/artio/run.sh`). BigLake taught one rule on the first attempt
(finding 54): a registered table's metadata must live under the catalog's
own warehouse by namespace and table, so a table's location is rewritten
to where the target wants it and only the landed data files follow the
replica prefix. The replicas are the same tables in namespaces with a
suffix, `raw_replica`, `silver_replica`, `gold_replica`, beside the day-6
tables the synchronous pass and the GKE run wrote.

**One pass, from a pod in the cloud.** The replicator runs where the
target lake is: a Job on the GKE cluster, the agent's Workload Identity
for GCS and BigLake, the demo user's AWS keys from Vault for the source. Into fresh namespaces,
`raw_dr`, `silver_dr`, `gold_dr`, so every byte is copied again and the
duration stands on its own:

| Table | Snapshots applied | Files copied | Wall |
|---|---|---|---|
| gold.branch_performance | 6 | 6 (34 KB) | 9 s |
| gold.customer_txn_summary | 6 | 6 (176 MB) | 17 s |
| gold.digital_engagement | 6 | 6 (24 KB) | 7 s |
| raw.branch | 12 | 6 (72 KB) | 11 s |
| raw.card_txn | 12 | 6 (5.47 GB) | 3 min 54 s |
| raw.customer_event | 12 | 6 (472 MB) | 32 s |
| raw.customer_profile | 12 | 198 (26.28 GB) | 4 min 13 s |
| silver.customer_dim | 11 | 11 (1.24 GB) | 1 min 8 s |

The whole lake, 34 GB and every snapshot of eight tables, in 10 minutes
35 seconds from a pod beside the target — the profile snapshots at
about 100 MB/s. The same pass had first been run from this machine, into
`raw_replica` and the rest, in 35 minutes, the profile snapshots alone
taking 25 through the laptop's link:
which is why a replicator belongs in the cloud, and why nothing about it
had to change to go there.

Every snapshot, not only the current one: the replicas carry the six
days' history — twelve snapshots on each bronze table, one append and
one partition replace per day — so time travel on the replica answers
as the primary does.

**What the replica reads back.** The same probes, against the replica
namespaces on BigLake (`evidence/cloud/replica/tables/`):

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-01 | 1545810 | 2284592795.559859 | 60 | 1958543818.3499994 |
| 2026-09-02 | 1545443 | 2288165193.52988 | 60 | 1961550419.3999996 |
| 2026-09-03 | 1546292 | 2286948260.7399516 | 60 | 1960806976.3399994 |
| 2026-09-04 | 1545656 | 2286325035.6500955 | 60 | 1960179625.6600006 |
| 2026-09-05 | 1546333 | 2286265654.979978 | 60 | 1960018871.0600004 |
| 2026-09-06 | 1545871 | 2286154371.630044 | 60 | 1959443813.26 |

Six rows, the same as Glue's six to the cent — read from files Artio
copied and manifests it rewrote, through a catalog it registered; the
`_dr` namespaces the cloud pass wrote read the same.

The bronze replicas, six partitions each of the same sizes; the silver
replica's versions by the day they started, the same counts Glue's
dimension shows after day 6; the digital and stream probes the same:

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-01 | 2000000 | 10000000 | 60 |
| 2026-09-02 | 2000000 | 10000000 | 60 |
| 2026-09-03 | 2000000 | 10000000 | 60 |
| 2026-09-04 | 2000000 | 10000000 | 60 |
| 2026-09-05 | 2000000 | 10000000 | 60 |
| 2026-09-06 | 2000000 | 10000000 | 60 |

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-01 | false | false | 466526 |
| 2026-09-01 | true | false | 9533474 |
| 2026-09-02 | true | false | 93260 |
| 2026-09-03 | true | false | 93288 |
| 2026-09-04 | true | false | 93331 |
| 2026-09-05 | true | false | 93297 |
| 2026-09-06 | true | false | 93350 |

![silver versions on the replica](evidence/cloud/replica/tables/table-probe.silver_versions.png)


What this pass adds to the argument: the two shapes are complements, and
the contract chooses. A table that must agree everywhere at the moment of
commit is written to every catalog by the load; everything else, and every
lake's disaster-recovery copy, follows a primary asynchronously with no
change to the jobs. Either way the tables are Iceberg, the catalogs are
whichever cloud offers them, and nothing in the platform knows the
difference.

## 11f. Three days with the primary moving: AWS, then GCP, then AWS again

The final shape. Raw is ingested to both clouds by the load itself, so
raw is never replicated. Silver and gold are built once a day, in
whichever cloud is primary that day, and Artio DR carries the day's
delta to the other cloud — forward to BigLake when AWS is primary, back
to Glue when GCP is. The primary moves three times: day 7 under AWS,
day 8 under GCP, day 9 under AWS again.

The replicator works in both directions, source and target each a
catalog plus a store — Glue over S3 or BigLake over GCS on either side.
The rewrite maps each table's location to where the target catalog
wants it, so a table's earlier files land back on their original paths
and only what is new is copied. Raaga has a switch, the primary cloud
for the day: one cloud's four ETL jobs enabled, the other's disabled,
the estate's phases waiting on the primary's builds. Ingestion's
contracts did not change: they already wrote to both catalogs.

**Baseline.** BigLake's silver and gold became replicas of Glue's, in
the same namespaces so one lineage continues on either side: the three
gold tables, six snapshots each, in 28 seconds; the dimension's eleven
snapshots, 1.24 GB, in 47 seconds, from a Job on GKE.

**Day 7, AWS primary.** Every ingestion to S3 and GCS, the four ETL
jobs on EKS. Then the forward delta from the GKE Job:

| Table | Snapshots applied | Files copied | Wall |
|---|---|---|---|
| gold.branch_performance | 1 | 1 (5.7 KB) | 4 s |
| gold.customer_txn_summary | 1 | 1 (29.4 MB) | 5 s |
| gold.digital_engagement | 1 | 1 (3.9 KB) | 3 s |
| silver.customer_dim | 2 | 2 (11.8 MB) | 6 s |

Forty-one megabytes, twenty-seven seconds: one day's gold and the
dimension's two snapshots of the day, nothing of the six days already
there. The replicator finds the delta the way Iceberg records it — the
snapshots the target lacks, in order — and copies the files those
snapshots added.

**Day 8, GCP primary.** The GKE jobs enabled and the EKS jobs disabled;
the ETL on GKE on top of the replicated silver and gold. The SCD2 build
on GKE closed 93,205 versions and wrote 186,410 rows, continuing the
lineage Artio had brought over. Then the reverse delta, a Job on EKS
beside Glue:

| Table | Snapshots applied | Files copied | Wall |
|---|---|---|---|
| gold.branch_performance | 2 | 2 (11 KB) | 2 s |
| gold.customer_txn_summary | 1 | 1 (29.4 MB) | 2 s |
| gold.digital_engagement | 2 | 2 (7.8 KB) | 2 s |
| silver.customer_dim | 2 | 2 (11.8 MB) | 4 s |

Glue after it: gold has eight days, the eighth 1,545,856 customers with
activity and a net of 1,961,240,198.59; the dimension's versions by the
day they started end with day 8's 93,205 — the number the GKE build
reported. The eighth day of silver and gold was computed in GCP and read
back from AWS.

**Day 9, AWS primary again.** The switch back; the ETL on EKS on top of
the dimension that GCP's build had advanced and Artio had brought back.
The day itself, once it ran: the profile ingest to both clouds in 8
minutes 18 seconds, the SCD2 build on EKS closing 93,368 versions and
writing 186,736 rows — the fourteenth and fifteenth snapshots of a
dimension whose twelfth and thirteenth were computed on GKE — the card
feed in 2 minutes, its summary of 1,545,414 customers in 62 seconds,
the branch and event feeds and their two gold tables, phase 5 at 22:28.

Then the forward delta once more:

| Table | Snapshots applied | Files copied | Wall |
|---|---|---|---|
| gold.branch_performance | 2 | 2 (11 KB) | 5 s |
| gold.customer_txn_summary | 2 | 2 (58.8 MB) | 7 s |
| gold.digital_engagement | 2 | 2 (7.8 KB) | 5 s |
| silver.customer_dim | 2 | 2 (11.8 MB) | 6 s |

Two snapshots on each gold table rather than one: day 9's, and the
day-8 partitions rewritten by ETL runs that fired when the primary was
switched. The replicator carried what Iceberg recorded, the rewrite
included — a delta is what changed, not what should have.

**What each cloud reads at the end.** The same probes against Glue and
against BigLake after day 9's delta
— the
two answers are byte-identical, so one table serves for both:

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-07 | 1545057 | 2286830581.649871 | 60 | 1959811767.0199988 |
| 2026-09-08 | 1545856 | 2288084090.1700234 | 60 | 1961240198.5899997 |
| 2026-09-09 | 1545414 | 2286440246.9798975 | 60 | 1959670299.0500011 |

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-01 | false | false | 746321 |
| 2026-09-01 | true | false | 9253679 |
| 2026-09-07 | true | false | 93222 |
| 2026-09-08 | true | false | 93205 |
| 2026-09-09 | true | false | 93368 |

Nine days of gold on either side, the seventh and ninth computed on EKS
and the eighth on GKE; a dimension whose versions were closed by three
builds in two clouds, read back the same from both. The tables do not
know which cloud built them.

A lake that lives in two clouds needs the raw layer written twice and
the derived layers computed once; the load does the first and the
primary's ETL the second, and the replicator's only job is the day's
delta in whichever direction the day needs. The primary moved twice and
nothing recomputed: each side's tables carry one lineage, the snapshots
numbered in order, some computed here and some there.

## 11g. A third cloud: ingestion to AWS, GCP and Azure at once, the ETL on AWS, then on Azure

The eleventh pass adds Azure, and adds it as a buyer has it: ADLS Gen2
as the landing, and, since Azure offers no Iceberg catalog of its own,
Apache Polaris on AKS as the catalog the platform brings, with its own
Postgres beside it and a fixed public name. The same
Raaga agent image runs on AKS in a third environment, `azure-aks`, the
service principal handed to the pod from a Secret the deploy script
makes out of Vault. Nothing in the pipelines changed but the catalog's
name; nothing in the contracts changed but a third mirror and a third
catalog on every ingestion.

**What Azure needed from the tools.** Less than expected, and all of it
found by a four-second pre-check rather than a day: snook-extract learned
to write `abfss://` destinations and mirrors, keeping the container and
account through the sink; snook-load learned to seed a new table's schema
from a file already landed on any object store, and to create a namespace
the way Polaris expects; Polaris itself wanted the catalog's base to be
the container, not a directory in it. Artio DR gained an `azure` store
and OAuth client credentials for the REST catalogs that use them, Polaris
among them.

**Day 10, AWS primary**: every
ingestion landed in S3 under Glue, in GCS under BigLake and in ADLS under
Polaris, one commit into each catalog:

| Run | Wall | Landed in |
|---|---|---|
| ingest-customer-profile | 28 min 3 s | S3+Glue, GCS+BigLake, ADLS+Polaris |
| ingest-card-txn | 10 min 13 s | S3+Glue, GCS+BigLake, ADLS+Polaris |
| ingest-branch | 17 s | S3+Glue, GCS+BigLake, ADLS+Polaris |
| ingest-customer-events | 85 s | S3+Glue, GCS+BigLake, ADLS+Polaris |

The profile snapshot took three times what it took with two clouds: the
extract writes the two mirrors up this machine's uplink and the loader
then pushes the primary's copy up the same link, 13 GB up one line for
4.4 GB of data. The shape is right and the line is the cost; a bank's
uplink is not a laptop's. The ETL ran on EKS as on day 9: the SCD2 build
closed 93,196 versions, the summary counted 1,545,196 customers, and the
delta went two ways at once, to BigLake from the GKE Job in 19 seconds
and to Polaris from the AKS Job, which had nothing yet and took the whole
lineage: the three gold tables, twelve snapshots each, and the
dimension's nineteen snapshots, 1.29 GB, in 1 minute 34 seconds. Polaris then read back ten days of
gold and the dimension's versions to the cent and the row.

**Day 11, Azure primary**: the registration
flipped to `RAAGA_ETL_PRIMARY=azure-aks` before the day, and this time
nothing fired on the switch — so the day began on its control file.
Every ingestion to three clouds again; then the four builds on AKS, on a
single node with Polaris and its Postgres beside them, on top of the
silver and gold Artio had brought from AWS the night before:

| Run | Wall | On |
|---|---|---|
| ingest-customer-profile | 17 min 46 s | this machine, to three clouds |
| etl-customer-dim-scd2-azure | 2 min 3 s | AKS: 93,302 versions closed, 186,604 rows written |
| ingest-card-txn | 3 min 52 s | this machine, to three clouds |
| etl-customer-txn-summary-azure | 46 s | AKS: 1,545,880 customers with activity |
| etl-branch-performance-azure, etl-digital-engagement-azure | 17 s, 28 s | AKS |

The dimension's fourteenth and fifteenth snapshots were computed on
Azure over a lineage whose eleventh and twelfth had been computed on
AWS and whose ninth and tenth on GCP.

Then the delta back, from Polaris over ADLS: to Glue over S3 from the
EKS Job in 8 seconds, and to BigLake over GCS from the GKE Job in 19 seconds.
Glue and Polaris read back the same eleventh day of gold to the cent:

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-10 | 1545196 | 2286325492.2099714 | 60 | 1959365602.3500023 |
| 2026-09-11 | 1545880 | 2285383188.8700256 | 60 | 1958259316.579999 |

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-10 | true | false | 93196 |
| 2026-09-11 | true | false | 93302 |

**What the two days say.** A third cloud joined without a line of
pipeline changing: a mirror and a catalog on each contract, an
environment in the registration, an agent image built with one
argument. The catalog Azure lacks was brought and the platform did not
mind whose it was; the ETL moved to it for a day and the other two
clouds read the result the next morning. What the third cloud cost was
the uplink from this machine.

## 12. What a reader sees

Every probe below is a snook-etl pipeline run against the lake after
day 4.

**The bronze tables, one partition per business day**: day 4 has one
profile fewer, the customer the bank deleted.

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-01 | 2000000 | 10000000 | 60 |
| 2026-09-02 | 2000000 | 10000000 | 60 |
| 2026-09-03 | 2000000 | 10000000 | 60 |
| 2026-09-04 | 2000000 | 9999999 | 60 |

![bronze partitions](evidence/tables/table-probe.bronze_partitions.png)

**The silver dimension's versions by the day they started**: 9,720,121
customers still on their day-1 version; 93,260, 93,287 and 93,331 current
versions opened on days 2, 3 and 4; 279,879 day-1 versions closed; one
version, opened on day 3, closed on day 4 as deleted.

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-01 | false | false | 279879 |
| 2026-09-01 | true | false | 9720121 |
| 2026-09-02 | true | false | 93260 |
| 2026-09-03 | true | false | 93287 |
| 2026-09-03 | false | true | 1 |
| 2026-09-04 | true | false | 93331 |

![silver versions](evidence/tables/table-probe.silver_versions.png)

**Three customers' histories** (customers 97, 197 and 297): each has a
version closed on the day it changed and an open one that started that
day, `business_date` the effective-from. Customer 97 is the customer
erased on day 3 and deleted at the source on day 4: both versions closed,
the second on 2026-09-04 as deleted, the history intact, and the
protected columns in it unreadable by anyone.

![customer histories](evidence/tables/table-probe.customer_dim_versions.png)

**The gold tables, one day per run**:

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-01 | 1545810 | 2284592795.559859 | 60 | 1958543818.3499994 |
| 2026-09-02 | 1545443 | 2288165193.52988 | 60 | 1961550419.3999996 |
| 2026-09-03 | 1546292 | 2286948260.7399516 | 60 | 1960806976.3399994 |
| 2026-09-04 | 1545656 | 2286325035.6500955 | 60 | 1960179625.6600006 |

![gold days](evidence/tables/table-probe.gold_days.png)

**What a reader of the card feed sees for day 4**: the PAN a token, the
business day a column:

![raw.card_txn, day 4](evidence/tables/table-probe.card_txn.png)

**What a reader of the profile sees**: a different key per customer on the
encrypted columns, the SSN with its shape, the pseudonym, the phone
keeping its last four:

![raw.customer_profile, day 4](evidence/tables/table-probe.customer_profile.png)

![gold.customer_txn_summary](evidence/tables/table-probe.customer_txn_summary.png)

![gold.branch_performance](evidence/tables/table-probe.branch_performance.png)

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
10,000,000 sightings; after the branch master, sixty more subjects, the
branches whose managers' names are encrypted under the branch's key.
On day 3 a deletion request arrived for customer 97, and the custodian
acted on it with the operator's own tool, which writes its attestation
before it reports success:

```
$ keyring-custodian status -subject customer:97
customer:97: live — operational key available
  seen in customer-profile-kyc

$ keyring-custodian erase -subject customer:97 -reason "deletion request DR-2026-0903-097" -requested 2026-09-03 -evidence-dir evidence/keyring/erasure
customer:97: erased
  across customer-profile-kyc
  1 key(s) destroyed: dek-aNfuxhz9dDlU
  actioned in 1 of 30 days — within the statutory window
  evidence: evidence/keyring/erasure/erase-customer_97-20260904T125011.857Z.json

$ keyring-custodian status -subject customer:97
customer:97: erased — operational key destroyed at 2026-09-04T12:50:11Z
  seen in customer-profile-kyc
```

Keyring's tables afterwards: `subject: 10000060, dataset_sighting: 10000060, erasure_event: 1`. Customer 97's rows are still in three
bronze partitions and in the dimension's history — nothing was found and
deleted — and the names, birth date and address in them are ciphertext
whose key no longer exists.

An erasure holds against the next snapshot, too. When the day-4 profile
snapshot arrived still carrying customer 97, Keyring refused to encrypt
for an erased subject and the ingestion stopped at the first such column:

```
extract: tokenize: column FIRST_NAME: keyring: subject customer:97 was erased at 2026-09-04T12:50:11Z
```

The system of record deleted the customer, the day was run again, and the
dimension closed the customer's version by absence. An erasure that the
next feed could undo would be no erasure.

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
card feed, phase 4 (branch Postgres and Keyring) for the branch master,
phase 5 (the constant plane alone) at the close.

| Day | Operator actions | Runs released by dependencies | First control file to phase 5 |
|---|---|---|---|
| 1 | 6 (phase 2, the Oracle load, three control files, the branch seed) | 6 | 15 min |
| 2 | 5 (phase 2, the day's changes, three control files) | 6 | 11.5 min |
| 3 | 5 | 6 | 11.5 min |
| 4 | 6 (phase 2, the day's changes, the schema change, three control files) | 6 | 11 min |

Eleven jobs, thirteen with the stream, four days, the same graph every day; the operator's part of
a day is starting it and dropping three files, and the platform's is the
rest.

![The jobs page, with the stream](evidence/raaga/jobs-graph-stream.png)


**What the cloud passes cost.** The demo's IAM user cannot read the
account's bill, so these are list prices in us-east-1 against the
resources the runs used, to be checked against Cost Explorer from an
account that can :

| Pass | What it used | Estimate |
|---|---|---|
| Run 1: four days from this machine to S3 under Glue | 28 GB stored on S3 ($0.023/GB-month); uploads free; the Glue Data Catalog inside its free tier; the ETL's reads of raw and silver from S3 to this machine, the one metered line — roughly 4–5 GB a day at $0.09/GB | about $0.02 a day of storage and $1.50–2.00 of egress for the four days |
| Run 2: day 5 under the master on EKS | the control plane, $0.10/h from the cluster's creation; two `m7i-flex.large` nodes at about $0.096/h each from 12:55 UTC; a 10 GiB gp3 volume and two root volumes, cents; the pod's reads inside the region, free; 1.4 GB in ECR, cents | about $0.30/h while the cluster is up — $0.50 for the day's hour and three quarters, $2.70 for the cluster's first thirteen hours |

The whole of the cloud work so far fits inside a Free Tier account's
credit. The egress in Run 1 is the only line that scales with the data,
and Run 2 shows how to make it zero: put the compute where the lake is.
Stopping the nodegroup  ends
the hourly charge; the control plane's $0.10/h ends with the cluster.

