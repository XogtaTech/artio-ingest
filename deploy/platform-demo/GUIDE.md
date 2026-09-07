# The Protected Data Plane: A Retail Bank Running Eleven Business Days On Premises and Across Three Clouds

A retail bank's data platform, built from nothing and run for eleven
business days. PCI tokenization and customer-level encryption happen
during ingestion, before a row lands anywhere; the sources stay on
premises and push the protected data to the cloud; ingestion lands in
three clouds at the same time, AWS, Google Cloud and Azure; disaster
recovery of the ETL runs on a different cloud provider; the workload is
swapped to that provider for a day and switched back. Every contract was authored in the snook UI, every pipeline in the
snooketl editor, every step driven by Raaga, and every claim below backed
by a screenshot, a run manifest or a probe of the tables. This is the third\ncomplete run on this machine; the two before it are in `GUIDE-previous.md`\nand in git.

## What you will see

1. **The platform assembled, from nothing** (0 to 2). The estate comes up,
   four contracts are composed in the authoring UI without a line typed by
   hand, four pipelines are drawn in the editor, and Raaga's graph shows
   the jobs and what waits on what.
2. **Three business days** (3 to 5). A control file releases each
   ingestion and names the day; ten million customer rows, two million
   card transactions and the branch master land as the day's partitions,
   the dimension closes and opens the versions that changed, and the gold
   tables own one day each. The numbers are read back after every day.
3. **PCI tokenization and customer-level encryption during ingestion,
   before landing on any cloud** (1, 3 to 5, 6b). The card number is
   tokenized through Custody and the person's names, birth date and address
   are encrypted under the customer's own key through Keyring, inside the
   extract stream, so no clear value reaches a disk, a
   lake or a cloud; what each service did is on the record with evidence
   a reader can check.
4. **The sources change under a running platform** (5b). A column
   arrives, a column is renamed, the contracts are edited in the UI, and
   day 4 lands without a rebuild.
5. **A fifth source, a Kafka stream** (5c). A topic is read as a
   bounded daily window that starts where the previous one stopped.
6. **On premises, push based** (5e, 5f). The sources stay where
   they are and nothing in the cloud reaches into the premises: the
   extract runs beside the sources, protects the data, pushes the day's
   shards up the uplink to the cloud's landing prefix and commits them
   through the cloud's catalog, with the control plane on EKS releasing
   the work and this machine's agent connecting outbound only.
7. **Ingestion to multiple clouds at the same time** (5d, 5g, 5k).
   One load commits the same files into every catalog it is given: two
   catalogs on one machine, then S3 with Glue and GCS with BigLake in a
   single commit, then a third, ADLS with Apache Polaris, on every
   ingestion of days 10 and 11 — with a Vault for every credential and no
   secret in a contract, an argument or a log.
8. **The same pipelines in the cloud** (5e, 5f). The lake on S3
   under Glue with nothing changed in the pipelines; the ETL in a pod on
   EKS beside the lake.
9. **Disaster recovery of the ETL on a different cloud provider** (5h, 5i).
   Artio DR replicates the whole lake, every snapshot of every table, from
   AWS to Google Cloud in ten and a half minutes; the same pipelines run
   on GKE against BigLake, the catalog's name the only change, and the
   gold comes out identical to the cent: the ETL can run on the other
   provider, which the switch in the next item relies on.
10. **Workload swap, and the switch back** (5j, 5k). Three days
   with the primary cloud moving from AWS to GCP and back, then two more
   with Azure joining: the ETL runs where the primary is, only the day's
   delta crosses in whichever direction the day needs, and every cloud
   reads the same tables at the end.
11. **The record** (6 to 9). What a reader sees in the tables,
   lineage and metrics, and what the estate cost, then what the run found.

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

## 0. Start from nothing

    ./estate.sh purge          # every container, volume and the demo's state
    ./estate.sh 1              # the constant plane: Raaga, the lake, metrics, lineage, authoring
    SNOOK_BIN=$HOME/.snook/bin ../../../raaga/.venv/bin/python raaga/register.py

The purge takes Raaga's Postgres and Marquez's data volumes with it now
(`docker rm -f -v`, then a volume prune), and continues past a failed
phase 0: the first purge of this run had left 65 runs of history, the
lineage and the lake's tables behind.

![Raaga after registration: eleven jobs, no runs](evidence/raaga/overview-day1.png)

## 1. The contracts, authored in the snook UI

Nothing in this run was written by hand into a contract. `ui/journey.py`
drives a real browser through the authoring UI for each source, taking a
screenshot at every step; `ui/<name>.json` holds the choices a reviewer
would make; the contract at the end is composed by the page, validated by
`snook-run validate` inside it, and written to `contracts/` by the API.

    ../../snook-api/.venv/bin/python ui/journey.py ui/customer-profile-kyc.json evidence/ui/customer-profile-kyc contracts/customer-profile-kyc.yaml
    ../../snook-api/.venv/bin/python ui/journey.py ui/card-txn.json            evidence/ui/card-txn            contracts/card-txn.yaml
    ../../snook-api/.venv/bin/python ui/journey.py ui/branch-lookup.json       evidence/ui/branch-lookup       contracts/branch-lookup.yaml

**1.1 The KYC customer profile (Oracle).** A connection by reference — the
DSN named by its environment variable `KYC_DSN`, never typed into the
page — the table, and a schema read of 200 sample rows across the 50
fields.

![The source, through a connection by reference](evidence/ui/customer-profile-kyc/02-source.png)
![Schema read](evidence/ui/customer-profile-kyc/03-schema-read.png)

**1.2 Classification, and what to do about it.** Nineteen recognisers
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

**1.3 The added column, the snapshot, the partition.** On the Contract
page the mapping panel adds `business_date` from `${run.business_date}`;
the load mode is `snapshot` with *Partition by* `business_date`; the table
is not in the catalog yet, so *Create it on the first run* is ticked.

![Added column](evidence/ui/customer-profile-kyc/06-added-column.png)
![Contract](evidence/ui/customer-profile-kyc/08-contract.png)
![Validated and saved](evidence/ui/customer-profile-kyc/09-validated.png)

**1.4 The card feed (mainframe EBCDIC).** The source is a landing pattern
and a copybook; snook-decode reads a bounded sample from the file to
propose the schema; the classifier finds the PAN, and the decision is
**vault-token**: the PAN leaves the extract as a token issued by Custody,
and nothing downstream ever holds cardholder data.

![Card: source](evidence/ui/card-txn/02-source.png)
![Card: classified](evidence/ui/card-txn/04-classified.png)
![Card: decisions](evidence/ui/card-txn/05-decisions.png)
![Card: contract](evidence/ui/card-txn/08-contract.png)

**1.5 The branch master (Postgres).** Sixty rows, and still three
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

## 1b. The pipelines, authored in the snooketl editor

The silver and gold pipelines were built in snooketl's editor — the
canvas, the inspector, Save — against a control plane that keeps the
pipelines in `etl/` and lets snook-etl judge every save
(`snooketl/services/api/control_plane.py`; the editor on :5175 proxies
`/v1` to it). `ui/etl-journey.py` clicks the pipeline in from its JSON:
Add source, columns, filters, Add join, Group and aggregate, Add target
load, the run parameters, Save.

    python3 ../../../snooketl/services/api/control_plane.py --pipelines etl --connections etl/connections.json --manifests evidence/etl --port 8000
    (cd ../../../snooketl/ui && npm run dev -- --port 5175)
    ../../snook-api/.venv/bin/python ui/etl-journey.py <pipeline.json> evidence/ui/etl/<name>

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

Three things the editor could not say until this run, and can now: a
block's own filters (pushed into the read: the day's partition), the run
parameters a pipeline declares, and an overwrite's filter. The saved
pipelines are equivalent to the ones the previous night ran by hand,
except that the editor writes `strategy: table` on an overwrite.

## 2. Raaga's graph

`raaga/register.py` registers eleven jobs and their schedules (thirteen once the stream joined, section 5c):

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

The operator's part of day 1, with everything authored: phase 2, the
Oracle table itself (day 1 only), three control files, and the branch
table's seed (day 1 only). Everything between is Raaga's.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | Oracle and Keyring up | 12 s |
| ingest-customer-profile | `customer_profile_2026-09-01.ctl` | 10,000,000 rows → `raw.customer_profile`, partition 2026-09-01; five names, birth date and address encrypted per customer, SSN and ID document format-preserved, email pseudonymised, phones and postal code masked | 445 s |
| etl-customer-dim-scd2 | the ingestion completing | 10,000,000 versions opened on 2026-09-01 | 104 s |
| estate-phase-3 | the SCD2 build completing | Custody built and up | 122 s |
| ingest-card-txn | `card_txn_2026-09-01.ctl` | 2,000,000 rows → `raw.card_txn`, partition 2026-09-01; every PAN a Custody token | 67 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,545,810 customers with activity | 14 s |
| estate-phase-4 | the card feed completing | branch Postgres up | 10 s |
| ingest-branch | `branch_2026-09-01.ctl` | refused: Keyring was down (README finding 12) | 6 s |
| estate-phase-4, again | the operator, after the fix | branch Postgres and Keyring up | 17 s |
| ingest-branch | `branch_2026-09-01.ctl`, re-sent | 60 rows → `raw.branch`, partition 2026-09-01; the manager's name encrypted, email pseudonymised, phone masked | 1 s |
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

![Runs: day 1](evidence/raaga/runs-day1.png)

## 4. Day 2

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

## 5. Day 3

The same two operator actions and three control files. Every ETL and
every estate move was released by its dependencies completing.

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
| etl-branch-performance | the branch and card ingestions completing | ran for 2026-09-02 (README finding 13); run again by hand for 2026-09-03 | 5 s |
| estate-phase-5 | both gold jobs completing | | 4 s |

Day 3 found the last fault of this pass: the estate jobs pass their
parameters down the chain, and a watch job's environment had put those
inherited values above the control file that had just released it, so
the branch performance ran for the day before. Inherited parameters are
marked as such now and sit lowest, the control file above them, the
run's own request on top. The card ingestion itself was never wrong:
snook-run reads the control file it was released by.

![Runs: day 3](evidence/raaga/runs-day3.png)

## 5b. Day 4: the sources change, the contracts are edited

A source does not keep its shape. On day 4 the KYC table gained a column
the business wanted (`LOYALTY_TIER`, from the credit score) and lost one
nobody downstream used (`PREFERRED_LANG`); the card feed arrived on its
second copybook, `REF-CODE-20` retired and `AUTH-CHANNEL` added after
`CHANNEL`. Both changes are ordinary source events, and both contracts
were edited in the UI to match — opened from *Open existing*, the source
read again, the classifier run over the new columns, the destination's
schema evolution set to *add missing columns*, validated and written
again. Nothing was authored from scratch.

    # the source changes, as Raaga jobs the operator starts
    oracle-day-changes   business_date=2026-09-04
    oracle-schema-change                                  # ALTER TABLE … ADD loyalty_tier; DROP COLUMN preferred_lang
    ./.state/gen-txn -rows 2000000 -day 4 -layout 2 -data … -copybook .state/data/card_txn_v2.cpy -marker …

    # the contracts, edited where they were authored
    ../../snook-api/.venv/bin/python ui/journey.py ui/customer-profile-kyc.json evidence/ui/customer-profile-kyc-day4 contracts/customer-profile-kyc.yaml --edit
    ../../snook-api/.venv/bin/python ui/journey.py ui/card-txn.json            evidence/ui/card-txn-day4            contracts/card-txn.yaml            --edit

What the edit looked like, for the profile contract. The classifier ran
over all 49 columns again; `LOYALTY_TIER` was among them and, being a
tier and not a person, drew no proposal — it went into the contract
in the clear, which is the right answer and one the reviewer confirmed
by leaving it so. Every one of the thirteen decisions from day 1 stood:
the five columns under Keyring encryption, the two format-preserved, the
four masked, the pseudonymised e-mail, the city left in the clear on the
record. `CREDIT_SCORE` was proposed again as a card number on the
strength of its name alone and again declined.

![day 4: the profile decisions after re-classification](evidence/ui/customer-profile-kyc-day4/06-decisions.png)

![day 4: the profile contract validated again](evidence/ui/customer-profile-kyc-day4/10-validated.png)

The card contract's edit was the same walk with a new copybook: the
source read again from `card_txn_v2.cpy`, `auth_channel` appearing where
`ref_code_20` had been, the PAN still going to the Custody vault, the
customer id still classified as personal data and left in the clear.

![day 4: the card feed read on its second copybook](evidence/ui/card-txn-day4/04-schema-read.png)

![day 4: the card contract written again](evidence/ui/card-txn-day4/09-contract.png)

This edit found the fault recorded as README finding 15: the first time
it was run, re-classifying replaced every decision with the classifier's
proposals, and the four columns the reviewer had declared by hand on
day 1 came out of the edit unprotected. The classify step now keeps a
decision for every column the source still has and takes proposals only
for columns without one. The screenshots above are from the second run.

The contracts are the same two files, one per source, with their
history in git: the diff of each is the source change and nothing else.

    $ git diff HEAD~1 -- contracts/customer-profile-kyc.yaml | grep '^[-+]'
    -  A full snapshot every business day, one partition per day.'
    +  A full snapshot every business day, one partition per day. From day 4 the table
    +  carries LOYALTY_TIER and no longer PREFERRED_LANG.'
    -  - name: PREFERRED_LANG
    -    type: char(2)
    -    nullable: true
    -    physical_type: utf8
    -    iceberg_type: string
    +  - name: LOYALTY_TIER
    +    type: nchar
    +    nullable: true
    +    physical_type: utf8
    +    iceberg_type: string
    +  schema_evolution: add

    $ git diff HEAD~1 -- contracts/card-txn.yaml | grep '^[-+]'
    -  partition per day.'
    +  partition per day. From day 4 the feed is on its second copybook: AUTH-CHANNEL added,
    +  REF-CODE-20 retired.'
    -  copybook: /home/artio/Desktop/XogtaTech/snook/deploy/platform-demo/.state/data/card_txn.cpy
    +  copybook: /home/artio/Desktop/XogtaTech/snook/deploy/platform-demo/.state/data/card_txn_v2.cpy
    +  - name: auth_channel
    +    type: display:cat0:x3
    +    nullable: false
    +    physical_type: utf8
    +    iceberg_type: string
    -  - name: ref_code_20
    -    type: display:cat0:x8
    -    nullable: false
    -    physical_type: utf8
    -    iceberg_type: string
    +  schema_evolution: add

**The run.** Day 4 was run three times before its record was right, and
each time the platform, not a reader, said what was wrong.

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 20 s |
| oracle-day-changes | the operator, `business_date=2026-09-04` | 100,000 profiles changed | 28 s |
| oracle-schema-change | the operator | `ADD loyalty_tier`, `DROP COLUMN preferred_lang` | 111 s |
| ingest-customer-profile | `customer_profile_2026-09-04.ctl` | **refused**: `keyring: subject customer:97 was erased at 2026-09-04T12:50:11Z` (README finding 16) | 4 s |
| ingest-customer-profile | the same file, after the source deleted customer 97 | 9,999,999 rows → partition 2026-09-04; `LOYALTY_TIER` added to the table | 350 s |
| etl-customer-dim-scd2 | the ingestion completing | 9,906,668 unchanged; 93,332 versions closed and reopened; customer 97 closed by absence | 146 s |
| estate-phase-3 | the SCD2 build completing | | 25 s |
| ingest-card-txn | `card_txn_2026-09-04.ctl` | 2,000,000 rows → partition 2026-09-04; `auth_channel` added to the table | 54 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,545,656 customers with activity | 14 s |
| estate-phase-4 | the card feed completing | | 21 s |
| estate-phase-5 | **fired early** on the summary alone (README finding 17) | stopped the branch Postgres | 4 s |
| ingest-branch | `branch_2026-09-04.ctl` | **refused**: the branch Postgres was down | 1 s |
| estate-phase-4 | the operator, after the Raaga fix | | 20 s |
| ingest-branch | `branch_2026-09-04.ctl`, re-sent | 60 rows → partition 2026-09-04 | 2 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 4 s |
| estate-phase-5 | the operator | | 4 s |

That closed the day, and the schema-evolution probe then showed both new
columns null on the new partition (findings 18 and 20: the loader's name
mapping had not followed the schema, and the card feed's Parquet carried
field ids numbered by position). With both fixed, the day was run again
from phase 2 — the same control files — and the card partition landed a
third time after the second fix; the dimension was rebuilt from its four
partitions so the erased customer's last version closed on the right day
(finding 19).

| Run | Released by | What it did | Wall |
|---|---|---|---|
| estate-phase-2 | the operator | | 17 s |
| ingest-customer-profile | `customer_profile_2026-09-04.ctl` | 9,999,999 rows → partition 2026-09-04 replaced; `name mapping of raw.customer_profile now covers LOYALTY_TIER` | 336 s |
| etl-customer-dim-scd2 | the ingestion completing | nothing changed since the first run | 139 s |
| estate-phase-3 | the SCD2 build completing | | 26 s |
| ingest-card-txn | `card_txn_2026-09-04.ctl` | 2,000,000 rows → partition replaced; `name mapping of raw.card_txn now covers auth_channel` | 48 s |
| etl-customer-txn-summary, estate-phase-4 | the card feed completing | | 14 s, 20 s |
| ingest-branch | `branch_2026-09-04.ctl` | 60 rows → partition replaced | 1 s |
| etl-branch-performance | the branch and card ingestions completing | | 4 s |
| estate-phase-5 | both gold jobs completing | | 4 s |
| etl-customer-dim-scd2 ×4 | the operator, `business_date` 09-01 to 09-04, on an empty table | the dimension rebuilt: 10,000,000 opened; 93,260, 93,288 and 93,332 closed and reopened; one deleted | 137–150 s each |
| estate-phase-3, ingest-card-txn | the operator; the card file, a third time | the partition replaced from a file without field ids | 37 s, 123 s |
| estate-phase-4, etl-customer-txn-summary | the card feed completing | | 20 s, 14 s |
| estate-phase-5 | the operator | | 4 s |

![Runs: day 4](evidence/raaga/runs-day4.png)

**What schema evolution left behind.** The catalog's record, and the probe
that reads every partition for the columns that changed
(`probe_schema_evolution`):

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

The new columns are populated on the partition that brought them and
null before it; the retired columns are kept, populated up to day 3 and
null on day 4. Nothing downstream was told: the SCD2 build, the gold
tables and every probe read the same tables as before, and the contract
that changed is the only file that changed.

## 5c. A fifth source: a Kafka stream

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

Adding the source found two things (README findings 21 and 22): the UI
would not read a stream's schema until its columns had been typed by
hand, and the extract's Kafka path did not know the flag that stamps the
business day on every row. Both are fixed; the first window was refused
until the second was, and every window after it read correctly.

## 5d. One load, several catalogs — and the estate's Vault

The cloud runs land the same day on five targets at once. Two things
make that a record rather than a claim, and both were built and proven
here first, against a second local catalog over a second bucket — the
stand-in for a second cloud.

**A mirror is a copy; a catalog is told.** A contract's `mirrors` are
further locations every shard is written to in the same pass as the
primary: one read of the source, byte-identical copies, the digest taken
above the fan-out, any location failing failing the run. New in this
pass, `catalogs_also` names the catalogs that are told about those
copies: the run loads once more per entry, with that catalog over that
mirror — the same partition replaced, the same schema evolution, the
same name-mapping upkeep, the classification onto that catalog's own
column metadata — and fails closed, naming the catalog, if any commit
does not land. Authored in the UI beside the mirrors:

![The branch contract: a mirror on a second bucket, and the second catalog told](evidence/ui/branch-lookup-also/09-mirrors-and-catalogs.png)

The branch feed then ran through Raaga as on any day. The run's log, the
extract manifest and the two ingest manifests are in
`evidence/multi/one-load-two-catalogs.txt`; the part that matters:

```
snook-extract: 60 rows -> …/branch-lookup-20260904T221730.parquet
snook-load: pushed 1 file(s) to s3://warehouse/landed/branch
snook-load: replaced partition business_date=2026-09-04 of raw.branch
snook-load: branch-lookup-20260904T221730.parquet already at s3://warehouse-b/landed/branch/…, not pushed again
snook-load: replaced partition business_date=2026-09-04 of raw.branch
```

One read, two buckets, two catalogs, one digest; the second catalog was
told about the copy the extract had already written and nothing was
uploaded twice. Both catalogs, asked directly, hold `raw.branch`
partitioned by the business day with the same classification on its
columns. The first attempt found README finding 23 on the way — the
copy carried a different name from the primary's and the loader pushed
it again — and a mirror is a location now, its copy named as the
primary's shard.

**The estate's Vault.** Every credential the demo has held in an
environment variable now lives in a HashiCorp Vault that joins the
estate's constant plane: file storage, so it survives a restart;
initialised once, unsealed on start; one policy over `secret/snook/*`; an
AppRole for each tool, its ids in `.state` at mode 600 and never printed.
The demo's own secrets were moved in — the KYC and branch DSNs, the
lake's properties, Keyring's restricted capability, the channels' brokers
— and a cloud's credentials go in through `vault/put.sh`, which prompts
and echoes nothing. The AppRole reads its policy's paths and is refused
outside them (a 403 on `secret/other/thing`, on the record); the Vault
was restarted, came back sealed, and was unsealed with the secrets
intact.

Then the branch contract was re-pointed at it, in the UI: a new
connection with a *credential reference* — `vault:secret/data/snook/branch#dsn` —
where the environment variable's name used to go, the contract validated
and written again, and the day-4 branch feed run through Raaga on it.

![A connection by Vault reference](evidence/ui/branch-lookup-vault/03-source.png)

```
$ grep dsn_ref contracts/branch-lookup.yaml
  dsn_ref: vault:secret/data/snook/branch#dsn
ingest-branch with a Vault reference: SUCCESS
password in the run log: 0
```

The run resolved the reference itself, logged in by AppRole, and the
password appears nowhere: not in the contract, not in the environment
file, not in the run's log. The same reference works from the authoring
API, which lists the table's columns through it, and from snook-ship and
snooketl, whose connections and catalogs carry references of the same
form.

## 5e. The same days, on AWS: bronze, silver and gold on S3 under Glue

The fifth pass. The estate purged and started from nothing, the Vault's
store the only thing kept; the same sources rebuilt; the five contracts
re-pointed in the snook UI at a catalog registered as `aws-glue` — the
Glue Data Catalog, its properties by Vault reference — with their landed
prefixes on a bucket made for the demo; the four pipelines re-pointed in
the snooketl editor at the same catalog, a diff of one field per block.
Then the days, from the same control files, with Raaga releasing every
step as before. The credentials came from CloudShell into the estate's
Vault through `vault/put.sh` and appear in no file of this repository.

**Before the first day, from this machine**: the loader created a
partitioned table through Glue, replaced its partition, and evolved its
schema; snooketl read it back from a catalogs file that carries only
references; a shard went up the uplink at 20 MB/s, which paces a profile
snapshot at about four minutes. The pre-checks found three things —
README findings 24 to 26 — and passed once they were fixed
(`evidence/cloud/aws-prechecks.txt`).

**Day 1.** Two more refusals on the way, both the platform's own and both
the same shape: a region the loader took from an environment the agent
does not have (finding 28), and a namespace snooketl created before asking
whether it existed (finding 29). Then the day as every day:

| Run | Released by | What it did | Wall |
|---|---|---|---|
| ingest-customer-profile | `customer_profile_2026-09-01.ctl` | 10,000,000 rows → `raw.customer_profile` on S3, partition 2026-09-01; 33 shards; 13 protections; the classification onto Glue's column parameters | 559 s |
| etl-customer-dim-scd2 | the operator, after finding 29 | 10,000,000 versions opened, read from S3, written to `silver.customer_dim` on Glue | 238 s |
| estate-phase-3 | the SCD2 build completing | | 111 s |
| ingest-card-txn | `card_txn_2026-09-01.ctl` | 2,000,000 rows → `raw.card_txn`, PANs tokenised | 120 s |
| estate-phase-4 | the card feed completing | | 26 s |
| etl-customer-txn-summary | the card feed and the SCD2 build completing | 1,545,810 customers with activity — the same number as the local pass | 46 s |
| ingest-branch | `branch_2026-09-01.ctl` | 60 rows → `raw.branch` | 6 s |
| ingest-customer-events | `customer_events_2026-09-01.ctl` | 1,000,000 messages → `raw.customer_event` | 70 s |
| etl-branch-performance | the branch and card ingestions completing | 60 branches | 30 s |
| etl-digital-engagement | the stream and the SCD2 build completing | 15 segment×channel rows | 23 s |
| estate-phase-5 | the three gold jobs completing | | 6 s |

The profile snapshot took 559 s against 445 s locally: the difference is
the upload. The gold table for the day has exactly the row count the
local pass had, which is the first line of the multi-cloud argument: the
same contract, the same pipeline, the same answer, a different lake.

**Days 2, 3 and 4** went as the local pass went, from the same control
files, with the day's changes in Oracle first and, on day 4, the schema
change and the two contracts edited in the UI at their new shapes.

| Day | Profile snapshot to S3 | Dimension on Glue | What the dimension found |
|---|---|---|---|
| 2 | 582 s | 314 s | 93,260 versions closed and reopened — the local pass's number |
| 3 | 609 s | 438 s | 93,288 — the local pass's number |
| 4 | 598 s | 430 s | 93,331 — the local pass's number; `LOYALTY_TIER` added to `raw.customer_profile` and `auth_channel` to `raw.card_txn` through Glue, the name mapping following |

Every run of the four days is in `evidence/cloud/runs-day1.txt` to
`runs-day4.txt`. The reading is the same as on the local pass, which is
the point: the platform did not know it had changed clouds. The profile
snapshot took about 600 s a day against 340 to 445 s locally — the
upload — and the dimension build 314 to 438 s against 105 to 146 s, which
is reading 4.7 GB back from S3 rather than from a disk beside it, and
writing the closed and reopened versions there. Nothing
else moved.

![Runs: the four days on AWS](evidence/cloud/runs-cloud.png)

**What a reader sees, on Glue.** The same probes as section 6, run from
this machine against the cloud catalog (`evidence/cloud/tables/`).

The bronze tables, one partition per business day:

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-01 | 2000000 | 10000000 | 60 |
| 2026-09-02 | 2000000 | 10000000 | 60 |
| 2026-09-03 | 2000000 | 10000000 | 60 |
| 2026-09-04 | 2000000 | 10000000 | 60 |

![bronze partitions on Glue](evidence/cloud/tables/table-probe.bronze_partitions.png)

Schema evolution on the cloud tables — the new columns populated on the
partition that brought them and null before it, the retired ones kept:

| business_date | profile_rows | preferred_lang_present | loyalty_tier_present | card_rows | ref_code_20_present | auth_channel_present |
|---|---|---|---|---|---|---|
| 2026-09-01 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-02 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-03 | 10000000 | 10000000 | 0 | 2000000 | 2000000 | 0 |
| 2026-09-04 | 10000000 | 0 | 10000000 | 2000000 | 0 | 2000000 |

The dimension's versions by the day they started, and the gold table's
four days:

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-01 | false | false | 279879 |
| 2026-09-01 | true | false | 9720121 |
| 2026-09-02 | true | false | 93260 |
| 2026-09-03 | true | false | 93288 |
| 2026-09-04 | true | false | 93331 |

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-01 | 1545810 | 2284592795.559859 | 60 | 1958543818.3499994 |
| 2026-09-02 | 1545443 | 2288165193.52988 | 60 | 1961550419.3999996 |
| 2026-09-03 | 1546292 | 2286948260.7399516 | 60 | 1960806976.3399994 |
| 2026-09-04 | 1545656 | 2286325035.6500955 | 60 | 1960179625.6600006 |

![gold days on Glue](evidence/cloud/tables/table-probe.gold_days.png)

The stream's four windows, each a day's million events and no other
day's:

| business_date | events | first_event_ts | last_event_ts |
|---|---|---|---|
| 2026-09-01 | 1000000 | 2026-09-01T00:00:00Z | 2026-09-01T23:59:59Z |
| 2026-09-02 | 1000000 | 2026-09-02T00:00:00Z | 2026-09-02T23:59:59Z |
| 2026-09-03 | 1000000 | 2026-09-03T00:00:00Z | 2026-09-03T23:59:59Z |
| 2026-09-04 | 1000000 | 2026-09-04T00:00:00Z | 2026-09-04T23:59:59Z |

Set the gold table's four rows beside section 6's: the customers with
activity, the purchases, the net — every value is the same to the cent.
The dimension's version counts are the same. The bronze partitions are
the same. Two lakes, on two kinds of catalog, in two places, from one set
of contracts and one set of pipelines: that is the multi-cloud argument
as a record, and the only thing a CDO needs to hold in order to change a
cloud is the catalog's name.

## 5f. Day 5: the master on EKS, the ETL in a pod, the lake unchanged

The sixth pass moves Raaga itself. The master, its scheduler, its
outcome consumer and its bus now run on an EKS cluster
(`cloud/aws/deploy.sh`: two `m7i-flex.large` nodes, the largest type a
Free Tier account may launch; the master on the cluster's own Postgres;
images built for x86 from this machine and pushed to ECR). Two agents
report to it. The cluster's agent, `eks-agent`, carries snooketl in its
image and reaches the lake through an EKS Pod Identity association on
its service account — no key in the cluster, no OIDC provider. This
machine's agent, `mac-host-agent`, connects outbound through two port
forwards and serves the environment `platform-demo`, where the sources,
the estate and the ingestion still live. The four ETL jobs were
re-registered with one environment variable changed
(`RAAGA_ETL_ENVIRONMENT=aws-eks`); nothing in a pipeline changed.

![the three environments, and who serves each](evidence/cloud/eks/raaga-03-environments.png)

**Day 5**, from the same control files, with a fifth day of changes in
Oracle and a fifth card feed on the second copybook. The master on EKS
released every step: the estate and the ingestion ran here, the four
ETL jobs ran in the pod.

| Started | Run | Environment | What it did | Wall |
|---|---|---|---|---|
| 13:56 | estate-phase-2 | platform-demo | Oracle and Keyring up | 23 s |
| 13:57 | oracle-day-changes | platform-demo | **refused**, twice: the staging loader still named `PREFERRED_LANG`, retired on day 4 (finding 37) | 3 s |
| 13:59 | oracle-day-changes | platform-demo | 100,000 profiles changed for 2026-09-05 | 26 s |
| 13:59 | ingest-customer-profile | platform-demo | 10,000,000 rows → `raw.customer_profile` on S3, partition 2026-09-05 | 593 s |
| 14:13 | etl-customer-dim-scd2 | **aws-eks** | **refused** in the pod: a directory beside the code in a read-only image (finding 39) | 0.2 s |
| 14:14 | etl-customer-dim-scd2 | **aws-eks** | **killed**, five times over an hour, at the pod's memory limit (findings 41–45) | — |
| 15:32 | etl-customer-dim-scd2 | **aws-eks** | 10,000,000 rows read from S3; 93,297 versions closed, 186,594 rows written to `silver.customer_dim`, merge-on-read; 5.2 GB spilled to the pod's scratch space | 174 s |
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
ships it to the master (`evidence/cloud/eks/pod-run-logs.txt`).

**What the pod found.** The SCD2 build that takes 139 s on this machine
was killed at the pod's limit five times. Not the hardware — the same
job needs the same memory in both places — but the ceiling: this machine
has memory to spare and never measured it; the pod has 6.8 GiB. The
merge held the day three times over — the ten million incoming rows, the
ten million open rows it read from the dimension to compare them with,
and one Arrow record of the whole result for the write. Bounding the
joins' memory did not reach any of the three; telling the Go runtime the
ceiling did not either. The engine changed instead, in three steps that
each proved insufficient until the last: the write in batches of a
million rows (finding 43), the open rows walked a batch at a time
(finding 44), and finally the whole history merge as the join it is —
both sides partitioned by key onto the pod's scratch space as they
stream past, one partition merged at a time with only its two halves
resident, the result read back into the table in batches (finding 45).
Memory now follows `-memory`, not the size of the day, on this machine
as much as in the pod. A pod with a limit found what a laptop with room
never would have.

**What a reader sees, after day 5.** The same probes as section 6, run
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

## 5g. Day 6: one load, two clouds — the ingestion fans out, the ETL stays where the lake is

The seventh pass adds a second cloud without adding a second pipeline.
A GCP project was set up from Cloud Shell the way the AWS account was —
a bucket, a BigLake metastore catalog with an Iceberg REST endpoint, a
service account with the least roles that work, its key into the estate's
Vault as one line — and the pre-checks from this machine passed every
step the first time they were reached (`evidence/cloud/gcp-prechecks.txt`):
the loader created a partitioned table through BigLake, refused a
replayed manifest, replaced a partition and evolved a schema; snooketl
read it back from a catalogs file of references. BigLake became a
catalog provider in every tool on the way (findings 46, 47).

Then the four contracts were edited in the snook UI, opened from *Open
existing* as on day 4: under *Also write to*, the GCS mirror; under *Add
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
| 17:17 | ingest-customer-profile | platform-demo | **refused** in under a second: the estate's environment file had overwritten the runner's arguments while loading two clouds (finding 48) | 0.4 s |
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
— the tables in section 6 refreshed (`evidence/cloud/tables/`).

What this pass shows is the shape of the multi-cloud argument, not its
end. The contract is the unit of multi-cloud: a destination with two
catalogs is one edit in the UI, and the run that follows lands in both
lakes as one transaction of the operator's intent, two of the catalogs'.
The compute is not the unit: it belongs where the lake is, which is why
GCP's silver and gold wait for the agent on GKE rather than being written
from the EKS pod across clouds.

## 5h. Day 6 again, on GKE: the same pipelines, the catalog's name changed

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
address the EKS cluster now exposes (finding 49) — and reaching BigLake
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
more, and the streamed merge spills five (finding 51) — then ran; the
scheduler released the three other jobs the moment their inputs were
complete, together, into one pod, which was killed (finding 52); one job
at a time per pod since, the rest ran in turn.

| Started | Run | Environment | What it did | Wall |
|---|---|---|---|---|
| 18:08 | etl-customer-dim-scd2-gcp | **gcp-gke** | 10,000,000 versions opened in `silver.customer_dim` on BigLake, merge-on-read; evicted twice for scratch space on the way (finding 51) | 786 s |
| 18:08 | etl-branch-performance-gcp | **gcp-gke** | 60 branches, the first gold table a pod in GCP wrote | 51 s |
| 18:21 | three jobs at once | **gcp-gke** | **killed** together in one pod (finding 52); cancelled, the jobs put on a one-per-pod resource | — |
| 18:39 | etl-customer-dim-scd2-gcp | **gcp-gke** | built again to release its dependants (finding 53): 10,000,000 unchanged, nothing written | 197 s |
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

## 5i. The asynchronous shape: Artio DR replicates the lake from AWS to GCP

The ninth pass is the other way to keep two clouds in step. Day 6 showed
the synchronous shape — one load, two commits, the writer paying for both
clouds. Artio DR is the asynchronous one: a primary lake, replicas that
trail it by the time the link takes, nothing changed in the jobs that
write. Artio DR mirrors Hadoop clusters from their change events rather
than from scans; an Iceberg lake carries its own change events in its
metadata — every snapshot names the manifests and every manifest names
the data files it added or removed — so the same principle needed a new
source and a new sink, not a new product (`artio-dr/docs/ICEBERG-REPLICATION.md`).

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
for GCS and BigLake, the demo user's AWS keys from Vault for the source
(`cloud/artio/gke/`, `cloud/artio/deploy-gke.sh`). Into fresh namespaces,
`raw_dr`, `silver_dr`, `gold_dr`, so every byte is copied again and the
duration stands on its own (`evidence/cloud/replica/artio-iceberg-gke.log`):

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
taking 25 through the laptop's link (`evidence/cloud/replica/artio-iceberg.log`):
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

## 5j. Three days with the primary moving: AWS, then GCP, then AWS again

The tenth pass is the final shape, and it is the one the earlier passes
were built toward. Raw is ingested to both clouds by the load itself, the
synchronous shape of day 6, so raw is never replicated. Silver and gold
are built once a day, in whichever cloud is primary that day, and Artio
DR carries the day's delta to the other cloud — forward to BigLake when
AWS is primary, back to Glue when GCP is. The primary moves three times:
day 7 under AWS, day 8 under GCP, day 9 under AWS again. What crosses
each time is only what the day added; what each cloud reads at the end
is the same lineage.

**Three things were missing, and were built.** The replicator had one
direction; it now has two, source and target each a catalog plus a store,
Glue over S3 or BigLake over GCS on either side, a Glue target committing
the way Glue's Iceberg tables commit, by pointing the table at the
rewritten metadata (`artio-dr/artio-drd/internal/icebergrepl`). The
rewrite maps each table's location to where the target catalog wants it,
so the reverse map lands a table's earlier files back on their original
paths and copies only what is new. And Raaga gained a switch:
`RAAGA_ETL_PRIMARY=aws-eks|gcp-gke` in `raaga/register.py` enables one
cloud's four ETL jobs and disables the other's, and points the estate's
phases at the primary's jobs so the day waits on the builds that are
actually running (finding 58). Ingestion's contracts did not change:
they already wrote to both catalogs.

**Baseline.** BigLake's own silver and gold from the GKE run gave way to
replicas of Glue's, in the same `silver` and `gold` namespaces so one
lineage continues on either side: the three gold tables, six snapshots
each, in 28 seconds; the dimension's eleven snapshots, 1.24 GB, in 47
seconds, from the GKE Job (`evidence/cloud/final/replicate-baseline-aws-to-gcp.log`).

**Day 7, AWS primary** (`evidence/cloud/final/runs-day7.txt`): every
ingestion to S3 and GCS, the four ETL jobs on EKS, the same durations as
day 5 within a few seconds. Then the forward delta, the GKE Job again
(`replicate-day7-aws-to-gcp.log`):

| Table | Snapshots applied | Files copied | Wall |
|---|---|---|---|
| gold.branch_performance | 1 | 1 (5.7 KB) | 4 s |
| gold.customer_txn_summary | 1 | 1 (29.4 MB) | 5 s |
| gold.digital_engagement | 1 | 1 (3.9 KB) | 3 s |
| silver.customer_dim | 2 | 2 (11.8 MB) | 6 s |

Forty-one megabytes, twenty-seven seconds: one day's gold and the
dimension's two snapshots of the day (the closes and the opens), nothing
of the six days already there. The replicator finds the delta the way
Iceberg records it — the snapshots the target lacks, in order — and
copies the files those snapshots added.

**Day 8, GCP primary** (`runs-day8.txt`): the registration flipped, the
GKE jobs enabled and the EKS jobs disabled, and the day ran with the
ETL on GKE on top of the replicated silver and gold. The SCD2 build on
GKE closed 93,205 versions and wrote 186,410 rows — continuing the
lineage Artio had brought over, the eleven snapshots of the dimension
now twelve and thirteen on BigLake. The day's first attempt at the
profile ingest failed at once: re-registering the schedules while the
day was under way fired the dependency-only jobs immediately, phase 3
among them, which stopped Oracle under the extract (finding 59); phase
2 was rerun and the day continued. The registration is now a thing done
before a day starts.

Then the reverse delta, a Job on EKS beside Glue, Pod Identity for S3
and Glue, the Google key from Vault for the source
(`cloud/artio/eks/`, `cloud/artio/deploy-eks.sh`;
`replicate-day8-gcp-to-aws.log`):

| Table | Snapshots applied | Files copied | Wall |
|---|---|---|---|
| gold.branch_performance | 2 | 2 (11 KB) | 2 s |
| gold.customer_txn_summary | 1 | 1 (29.4 MB) | 2 s |
| gold.digital_engagement | 2 | 2 (7.8 KB) | 2 s |
| silver.customer_dim | 2 | 2 (11.8 MB) | 4 s |

The first run of this Job reached the S3 write and was refused: the
replicator's S3 client sends a Content-MD5 with every upload and had
never signed it, which MinIO and the test fake forgave and S3 does not
(finding 63). Two more findings came from getting the Job there at all:
the demo user may push to the repositories it was given and create
none, so the image lives under one of them (finding 60); and the
replicator's hand-rolled AWS clients had to learn the pod's credentials
(finding 61).

Glue after the reverse delta, the probes against `aws-glue`
(`evidence/cloud/final/tables/*.after-day8.aws.csv`): gold has eight
days, the eighth 1,545,856 customers with activity and a net of
1,961,240,198.59; the dimension's versions by the day they started end
with day 8's 93,205 — the number the GKE build reported. The eighth day
of silver and gold was computed in GCP and read back from AWS.

**Day 9, AWS primary again** (`runs-day9.txt`): the switch back, before
the day started this time — and the AWS ETL jobs fired at once all the
same, the SCD2 build on day 8's feed, phase 3 on the SCD2 build, Oracle
stopped under the day-9 extract. Finding 59 had the observation and the
wrong lesson: a job that only waits on others keeps the slot of its
dependencies' last completion, and while the job was disabled nothing
claimed it, so enabling it was, to the scheduler, a slot come due. The
scheduler now settles a slot that comes due while the job is disabled,
and enabling a job is no longer a request to catch up on the day it sat
out (finding 64); the fix went to the cluster's master in the middle of
the day (findings 65 and 66 came from getting it there), and the day
was run again from phase 2 — the ETL on EKS on top of the dimension
that GCP's build had advanced and Artio had brought back. The day itself, once it ran: the profile ingest to both clouds in 8
minutes 18 seconds, the SCD2 build on EKS closing 93,368 versions and
writing 186,736 rows — the fourteenth and fifteenth snapshots of a
dimension whose twelfth and thirteenth were computed on GKE — the card
feed in 2 minutes, its summary of 1,545,414 customers in 62 seconds,
the branch and event feeds and their two gold tables, phase 5 at 22:28.

Then the forward delta once more (`replicate-day9-aws-to-gcp.log`):

| Table | Snapshots applied | Files copied | Wall |
|---|---|---|---|
| gold.branch_performance | 2 | 2 (11 KB) | 5 s |
| gold.customer_txn_summary | 2 | 2 (58.8 MB) | 7 s |
| gold.digital_engagement | 2 | 2 (7.8 KB) | 5 s |
| silver.customer_dim | 2 | 2 (11.8 MB) | 6 s |

Two snapshots on each gold table rather than one: the day-8 partitions
the spurious 21:50 runs rewrote, and day 9's. The replicator carried
what Iceberg recorded, the rewrite included — a delta is what changed,
not what should have.

**What each cloud reads at the end.** The same probes against Glue and
against BigLake after day 9's delta
(`evidence/cloud/final/tables/probe.*.after-day9.{aws,gcp}.csv`) — the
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

**What the three days say.** A lake that lives in two clouds needs the
raw layer written twice and the derived layers computed once; the load
does the first and the primary's ETL the second, and the replicator's
only job is the day's delta in whichever direction the day needs. The
primary moved twice and nothing recomputed: each side's tables carry
one lineage, the snapshots numbered in order, some computed here and
some there. Pointing the estate at a cloud is one variable in a
registration; the tables do not know which cloud built them.

## 5k. A third cloud: ingestion to AWS, GCP and Azure at once, the ETL on AWS, then on Azure

The eleventh pass adds Azure, and adds it as a buyer has it: ADLS Gen2
as the landing, and, since Azure offers no Iceberg catalog of its own,
Apache Polaris on AKS as the catalog the platform brings, with its own
Postgres beside it and a fixed public name (`cloud/azure/`). The same
Raaga agent image runs on AKS in a third environment, `azure-aks`, the
service principal handed to the pod from a Secret the deploy script
makes out of Vault. Nothing in the pipelines changed but the catalog's
name; nothing in the contracts changed but a third mirror and a third
catalog on every ingestion (`cloud/azure/wire.sh`).

**What Azure needed from the tools.** Less than expected, and all of it
found by a four-second pre-check rather than a day
(`evidence/cloud/azure-prechecks.txt`): snook-extract learned to write
`abfss://` destinations and mirrors, keeping the container and account
through the sink; snook-load learned to seed a new table's schema from a
file already landed on any object store, and to create a namespace with
an empty property map rather than a null one, which Polaris reads as a
custom, empty location and refuses (finding 68); Polaris itself wanted
the catalog's base to be the container, not a directory in it (finding
67). Artio DR, in your commit, had gained an `azure` store and OAuth
client credentials; one path was wired on top, a plain `rest` catalog
taking those credentials, since Polaris is one.

**Day 10, AWS primary** (`evidence/cloud/final/runs-day10.txt`): every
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
dimension's nineteen snapshots, 1.29 GB, in 1 minute 34 seconds
(`replicate-day10-aws-to-azure.log`). Polaris then read back ten days of
gold and the dimension's versions to the cent and the row
(`tables/probe.*.after-day10.azure.csv`).

The day had two stumbles of its own. The first profile ingest failed in
three seconds: the extract had no Azure identity, because this machine's
agent inherits its environment from the shell that starts it and that
shell had sourced AWS's secret and not Azure's (finding 69). And when the
API tunnel to the EKS master dropped mid-day, the estate's phase 3 took a
failed health check for a missing master and started the local one
beside it, two schedulers for a quarter of an hour, caught before a
control file landed (finding 70). Both are the demo's own habits; the
platform did what it was told.

**Day 11, Azure primary** (`runs-day11.txt`): the registration
flipped to `RAAGA_ETL_PRIMARY=azure-aks` before the day, and this time
nothing fired on the switch — the scheduler settles a disabled job's
slots as they pass (finding 64) — so the day began on its control file.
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
AWS and whose ninth and tenth on GCP. The day's first dispatch found the
AKS agent dead: its connection to the bus on EKS runs through a public
load balancer that drops an idle connection without saying so, and the
agent's store used that connection after an hour's quiet and died on the
first statement, five times over (finding 71). Keepalives on the DSN,
a store that checks its connection before using it, and the dispatch was
taken twenty minutes late.

Then the delta back, from Polaris over ADLS: to Glue over S3 from the
EKS Job in 8 seconds (`replicate-day11-azure-to-aws.log`), and to BigLake over GCS
from the GKE Job in 19 seconds (`replicate-day11-azure-to-gcp.log`).
Glue and Polaris read back the same eleventh day of gold to the cent
(`tables/probe.*.after-day11.{aws,azure}.csv`):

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
the uplink from this machine, and what it found was the demo's own
habits: an agent whose identity is whatever shell started it, an estate
that mistakes an unreachable master for a missing one, and a connection
through a load balancer that no one had left idle for an hour before.

## 6. What a reader sees

Every probe below is a snook-etl pipeline in `etl/` run against the lake
after day 4, rendered by `evidence.py tables`.

**The bronze tables, one partition per business day** (`probe_bronze_partitions`):
day 4 has one profile fewer, the customer the bank deleted.

| business_date | card_txn_rows | customer_profile_rows | branch_rows |
|---|---|---|---|
| 2026-09-01 | 2000000 | 10000000 | 60 |
| 2026-09-02 | 2000000 | 10000000 | 60 |
| 2026-09-03 | 2000000 | 10000000 | 60 |
| 2026-09-04 | 2000000 | 9999999 | 60 |

![bronze partitions](evidence/tables/table-probe.bronze_partitions.png)

**The silver dimension's versions by the day they started**
(`probe_silver_versions`): 9,720,121 customers still on their day-1
version; 93,260, 93,287 and 93,331 current versions opened on days 2, 3
and 4; 279,879 day-1 versions closed; one version, opened on day 3,
closed on day 4 as deleted.

| business_date | is_current | is_deleted | versions |
|---|---|---|---|
| 2026-09-01 | false | false | 279879 |
| 2026-09-01 | true | false | 9720121 |
| 2026-09-02 | true | false | 93260 |
| 2026-09-03 | true | false | 93287 |
| 2026-09-03 | false | true | 1 |
| 2026-09-04 | true | false | 93331 |

![silver versions](evidence/tables/table-probe.silver_versions.png)

**Three customers' histories** (`probe_customer_dim_versions`, customers
97, 197 and 297): each has a version closed on the day it changed and an
open one that started that day, `business_date` the effective-from.
Customer 97 is the customer erased on day 3 and deleted at the source on
day 4: both versions closed, the second on 2026-09-04 as deleted, the
history intact, and the protected columns in it unreadable by anyone.

![customer histories](evidence/tables/table-probe.customer_dim_versions.png)

**The gold tables, one day per run** (`probe_gold_days`):

| business_date | customers_with_activity | purchases | branches | net |
|---|---|---|---|---|
| 2026-09-01 | 1545810 | 2284592795.559859 | 60 | 1958543818.3499994 |
| 2026-09-02 | 1545443 | 2288165193.52988 | 60 | 1961550419.3999996 |
| 2026-09-03 | 1546292 | 2286948260.7399516 | 60 | 1960806976.3399994 |
| 2026-09-04 | 1545656 | 2286325035.6500955 | 60 | 1960179625.6600006 |

![gold days](evidence/tables/table-probe.gold_days.png)

**What a reader of the card feed sees for day 4** (`probe_card_txn`): the
PAN a token, the business day a column:

![raw.card_txn, day 4](evidence/tables/table-probe.card_txn.png)

**What a reader of the profile sees** (`probe_customer`): a different key
per customer on the encrypted columns, the SSN with its shape, the
pseudonym, the phone keeping its last four:

![raw.customer_profile, day 4](evidence/tables/table-probe.customer_profile.png)

![gold.customer_txn_summary](evidence/tables/table-probe.customer_txn_summary.png)

![gold.branch_performance](evidence/tables/table-probe.branch_performance.png)

## 6b. Custody and Keyring: what protected the data, on the record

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
capability at Custody's gateway, and the demo's three test principals show
it. One token from the day-2 feed, presented by each (the PAN masked here;
the settlement principal received it whole):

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
whose key no longer exists. The attestation is
`evidence/keyring/erasure/erase-customer_97-20260904T125011.857Z.json`.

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

The estate moved between its phases fifteen times over the first three days,
every transition but the first of each day released by the work that
needed it completing. Phase 2 (Oracle and Keyring) for the profile
snapshot, phase 3 (Custody) for the card feed, phase 4 (branch Postgres,
and Keyring since this pass) for the branch master, phase 5 (the constant
plane alone) at the close.

| Day | Operator actions | Runs | First control file to phase 5 |
|---|---|---|---|
| 1 | 6 (phase 2, the Oracle load, three control files, the branch seed) plus phase 4 again after finding 12 | 12 | 15 min |
| 2 | 5 (phase 2, the day's changes, three control files) | 11 | 11.5 min |
| 3 | 5, plus one branch performance by hand after finding 13 | 11 | 11.5 min |
| 4 | 6 (phase 2, the day's changes, the schema change, three control files), plus phase 4 and phase 5 by hand after finding 17; then the day again after findings 18–20 | 17, then 23 | 11 min; the whole of day 4, first control file to last close, 72 min |


**What the cloud passes cost.** The demo's IAM user cannot read the
account's bill, so these are list prices in us-east-1 against the
resources the runs used, to be checked against Cost Explorer from an
account that can (`aws ce get-cost-and-usage`, which lags a day):

| Pass | What it used | Estimate |
|---|---|---|
| Run 1: four days from this machine to S3 under Glue | 28 GB stored on S3 ($0.023/GB-month); uploads free; the Glue Data Catalog inside its free tier; the ETL's reads of raw and silver from S3 to this machine, the one metered line — roughly 4–5 GB a day at $0.09/GB | about $0.02 a day of storage and $1.50–2.00 of egress for the four days |
| Run 2: day 5 under the master on EKS | the control plane, $0.10/h from the cluster's creation; two `m7i-flex.large` nodes at about $0.096/h each from 12:55 UTC; a 10 GiB gp3 volume and two root volumes, cents; the pod's reads inside the region, free; 1.4 GB in ECR, cents | about $0.30/h while the cluster is up — $0.50 for the day's hour and three quarters, $2.70 for the cluster's first thirteen hours |

The whole of the cloud work so far fits inside a Free Tier account's
credit. The egress in Run 1 is the only line that scales with the data,
and Run 2 shows how to make it zero: put the compute where the lake is.
Stopping the nodegroup (`cloud/aws/down.sh`, or scaling it to zero) ends
the hourly charge; the control plane's $0.10/h ends with the cluster.

## 9. What the run found

The README's findings list what this run found and what changed because
of it: `README.md`. Day 4 alone found five (16 to 20): an erasure the
source had not honoured, an estate that closed early, and three ways a
column added by schema evolution can be read wrong — and every one was
caught by the platform's own refusal or by a probe in this record, not by
a reader of the tables.
