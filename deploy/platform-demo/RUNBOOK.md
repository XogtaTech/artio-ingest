# Running the demo within one machine's memory

The Docker VM has 16 GB and the Mac 24 GB. Everything at once is 14 GB in the
VM plus 3–4 GB of artio-extract or artio-etl on the host, and that is what ran
the machine out of memory. Nothing in the demo needs everything at once, so
the estate is run in phases, and — the part that was missing — **each phase
stops what the next one does not need.** Starting is easy to remember;
stopping is what a runbook forgets, so it is not left to a person.

## The reconciler

`estate.sh <phase>` brings the machine to a phase: it stops every service the
phase does not name, then starts the ones it does, then prints what is up and
what it costs. Stopped means `docker stop` — memory freed, data kept in its
volume — so a service comes back in seconds when a later phase needs it.

| Phase | Up | Stopped | VM (10M run) | Host |
|---|---|---|---|---|
| 1 | the constant plane: Artio Orchestra (host) and its Postgres, the lake (MinIO + Iceberg catalog), observability, lineage (Marquez), Vault, authoring | everything else | 1.3 GB | 0.3 GB |
| 2 | phase 1 + Oracle + Artio Keyring (pair + artio-keyringd, capped at 6 GB) | Artio Custody, branch Postgres, Kafka | 6.8 GB | 3.0 GB (artio-extract) |
| 3 | phase 1 + Artio Custody (8 containers) | Oracle, Artio Keyring, branch Postgres, Kafka | 2.0 GB | 1.0 GB (artio-decode + extract) |
| 4 | phase 1 + branch Postgres + Kafka + Artio Keyring (the contracts' encryption) | Oracle, Artio Custody | — | 3.5 GB (artio-etl) |
| 5 | Artio Orchestra and its Postgres, the lake, observability, lineage, Vault | everything else | 1.3 GB | — |
| 0 | nothing | everything, Artio Orchestra included | 0 | 0 |

The VM figures are from the 10,000,000-customer run, before Kafka and Vault
joined the estate; phase 4 has not been measured since it gained Artio
Keyring. At the tester's 100,000 customers the VM peaked well inside 7.7 GB
(phase 5 at 1.9 GB on 2026-12-02).

`estate.sh status` shows the same table for the live machine; `estate.sh
purge` is the only command that deletes anything.

Footprints are the measured idle figures from this run: artio-keyringd 2.9 GB
with its 22M-key index, Oracle 2.2 GB, the branch Postgres 1.1 GB, MinIO
and the catalog 0.8 GB, Artio Custody 0.6 GB, Artio Keyring's Postgres pair 0.35 GB,
observability 0.3 GB, Artio Orchestra's Postgres 0.15 GB. Not part of the demo and
never started by the reconciler: the artio-test stack, DB2, MSSQL, Sybase,
HANA (about 8 GB on its own), MongoDB, the Vault rig.

## The DAG carries the lifecycle

`artio-orchestra/register.py` registers the estate transitions as jobs and makes the
work depend on them:

    estate-phase-2 → ingest-customer-profile → etl-customer-dim-scd2
                  → estate-phase-3 → ingest-card-txn
                  → estate-phase-4 → ingest-branch, ingest-customer-events
                  → etl-customer-txn-summary   (card txn + dimension)
                    etl-branch-performance     (branch + card txn)
                    etl-digital-engagement     (customer events + dimension)
                  → estate-phase-5

    outside the chain, run by day.sh or by hand: oracle-day-changes (a day's 1%
    of profile changes), oracle-schema-change (LOYALTY_TIER in, PREFERRED_LANG out)

Every `ingest-*` job is released by its control file in `.state/landing`
(`customer_profile_*`, `card_txn_*`, `branch_*`, `customer_events_*`, all
`.ctl`); `day.sh` lands each one when its source is up for the day. The same
graph runs every business day: `etl-customer-dim-scd2` dates each version
by the ingested `business_date`, so there is no separate day-1 and day-2 job.

`ingest-card-txn` has no clock: its schedule names a watch on the landing
directory for the feed's control file (`card_txn_*.ctl`, JSON), and Artio Orchestra's
Agent holds the dispatched job until one has landed and sat still, then
runs it with the marker's fields as `ARTIO_ORCHESTRA_PARAM_*` and its path as
`ARTIO_ORCHESTRA_MARKER_FILE`; artio-run takes the data file the marker names and
reconciles what it promises (`records`, `bytes`, `sha256`/`md5`/`sha1`/`crc32`),
recording every check on the run manifest; its `business_date` is `${run.business_date}`. When the run succeeds the Agent
renames the marker `<name>.used` unless the contract archived it. `ingest-customer-profile` is
released the same way by `customer_profile_*.ctl`, whose `mode` picks the
watermark delta or a reload. The contract's own ledger takes the oldest file it has
not ingested, so a file is never taken twice, and the contract's `archive_to`
moves the file out of the landing directory as the last step of the run.
`ingest-customer-profile` is one job: its first run is the full load, every
later run the watermark delta, and Run now with `mode=full` a reload.

Every estate job also claims one unit of a Artio Orchestra resource,
`estate-transition`, with capacity one: two transitions can never overlap,
whatever order requests arrive in — a backlog of Run now clicks once
released a phase-5 into a phase-2 and stopped Oracle under a running load.

`estate-phase-3` depends on the last job that needs Oracle and Artio Keyring, so
Artio Orchestra stops them the moment that job succeeds and before Artio Custody starts.
`estate-phase-5` depends on the last three ETL jobs and stops the branch
Postgres. A manual **Run now** waits until the job's dependencies have a
successful latest run, so the whole day is one Run now per estate job, in
order — or one on `estate-phase-5`, which pulls the chain. The estate jobs
run `estate.sh` through the same Agent, which is why `estate.sh` never
stops Artio Orchestra from inside a phase: only `estate.sh 0` at a shell does that.

## From nothing

`./run-all.sh` runs this whole sequence unattended; its options
(`--accept-db2-licence`, `--sources`, `--sets`, `--with-hadoop-dr`,
`--customers`, `--days`, `--keep`, `--stop-after`; `./run-all.sh --help`)
are every choice it makes, so nothing is asked once it starts.

By hand, the same as `GUIDE.md` section 1. `day.sh` rebuilds the sources for
each day: the customer profile in the bank's core database (Oracle, or
Postgres when `run-all.sh --sources` leaves Oracle out; the phase table above
was measured with Oracle), the branch table, the day's Kafka window, the
mainframe feed. Nothing is loaded by hand.

    ./setup.sh                 # once: the tools, the Python environments, the consoles' packages
    ./estate.sh purge          # the only command that deletes anything
    ./estate.sh 1
    ../../../artio-orchestra/.venv/bin/python artio-orchestra/register.py
    ./day.sh 1                 # business date 2026-09-01, 100,000 customers
    ./keys/keys.sh             # key management: Custody's card-number key rotated, customer 97 erased
                               # (crypto-shredding), Keyring's KEK rotated; day 2 runs on the new keys
    ehr/.venv/bin/python look.py show   # customer 97 and one card: at the bank, in the lake, after the erasure
    ./day.sh 2                 # 2026-09-02: 1% of the profiles change
    ./day.sh 3                 # and so on; each day is the same graph
    ./ehr/onboard.sh all       # the EHR databases, onboarded through Onboard schema (GUIDE.md 2.6);
                               # Db2 needs ARTIO_WITH_DB2=1 ./setup.sh first (IBM's driver, IBM's licence),
                               # HANA an x86-64 Linux host: without them `all` leaves those kinds out and says so
    ./bank/onboard.sh all      # the bank's debit databases, the same way
    ./dr/dr.sh all             # Artio DR: bank-lake to the second catalog, and a Kerberized Hadoop and Hive

Every component of the platform runs in that sequence: artio-ingest,
artio-etl, Artio Orchestra, Artio Keyring and Artio Custody through the days
and the two sets; mainframego under artio-decode, and mainframeconv reading
the EHR set's EBCDIC files a second way (`ehr.sh` checks every value it gives
against the rows the files were written from); Artio DR replicating every
bank-lake table to the second catalog and proving the replica, then, in a
container of its own, a Kerberized HDFS and Hive Metastore reached by
artio-drd, with thriftsasl taking the metastore by delegation token.

`register.py` also creates the `ingest-lane` resource that onboarded
pipelines run on (`ARTIO_ORCHESTRA_INGEST_LANE`, 4 at a time); without it
the Onboard schema page refuses to register them, because Artio Orchestra
would hold their runs forever.

For a different size, give it to day 1 (`./day.sh 1 1000000`) or set
`ARTIO_DEMO_CUSTOMERS`. Day 1 keeps the count in `.state/scale.env`, later
days read it from there and refuse a different one, and a purge clears it.
"Larger runs" below says what each size needs.

Then the evidence:

    ehr/.venv/bin/python artio-orchestra/console.py evidence/artio-orchestra         # overview, jobs, environments, lineage, runs
    ehr/.venv/bin/python evidence.py observability evidence/observability
    ehr/.venv/bin/python evidence.py lineage evidence/lineage
    ./estate.sh 0

`GUIDE.md` is the same sequence as it was actually run, with the screenshot
at every step.

## Why the order

Phase 2 before 3: the two largest services, Oracle and Artio Keyring, must be gone
before Artio Custody's eight containers start, and Artio Keyring's day-2 re-encryption
is the load that proved the heap policy. Phase 3 before 4: the feed must be
in `raw.card_txn` before the summaries read it. Phase 4 last among the
loads: the gold builds are artio-etl's largest runs, and they run once Oracle
and Artio Custody are gone. The SCD2 dimension runs in phase 2, straight
after the profile it reads, because every gold build joins to it.

## Larger runs

One number sizes the whole day: the customer count (`ARTIO_DEMO_CUSTOMERS`,
100,000 unless set). Each day has a card feed of a fifth of that, an event
stream of a tenth, and, from day 2, changes to a hundredth of the profiles.
Branches stay at 60.

Two sizes have been run end to end on this machine. Nothing in between has
been measured.

| | 100,000 (the default) | 10,000,000 (the run in GUIDE.md) |
|---|---|---|
| Per day | 20,000 card txns, 10,000 events, 1,000 changed profiles | 2,000,000 card txns, 1,000,000 events, 100,000 changed profiles |
| Docker VM memory | the default 8 GB is enough (days 1–3 ran in 7.7 GB) | **at least 10 GB**: phase 2 peaks at 6.8 GB (Artio Keyring 2.9 GB, Oracle 2.2 GB) |
| Mac memory | any Mac that runs Docker Desktop | 24 GB: artio-extract 3.0 GB and artio-etl up to 5.6 GB run on the host, beside the VM |
| Wall clock | about 3 minutes a day (day 1 includes the Oracle load) | day 1 about 20 minutes (Oracle load ≈150 s, profile ingest 448 s, card feed 285 s, SCD2 123 s); later days less, the SCD2 on 100,000 changes 502 s |
| Disk | after two days: Oracle's container 3.4 GB (mostly its own database files), the lake 135 MB, `.state` 150 MB, plus the images | not measured |

What to change on the way up:

- **Docker Desktop's memory** (Settings → Resources). This is what a
  tester most often has to change. Phase 2 holds Oracle and Artio Keyring
  together, and Artio Keyring holds one key per customer in its index, so
  phase 2 grows with the customer count.
- **`KEYRING_MEM`** (default `6g`) caps artio-keyringd's container. Its
  memory policy kept the 10,000,000 load at 1.04 GB, but its idle index was
  2.9 GB with 22 million keys. Keep the cap below what the VM has left once
  Oracle is up.
- **`DAY_TIMEOUT`** (default 7200 s) is how long `day.sh` waits for a day,
  and each job's own timeout in `register.py` is also 7200 s. 10,000,000
  fits comfortably. A larger count needs both raised.
- Do not pass the extract's `-*-concurrency` flags to make it faster. They
  override the sizing the tools do themselves.

Step up one size at a time: 1,000,000 after 100,000, then 10,000,000. Each
size needs a purge first (`./estate.sh purge`, then `./day.sh 1 <count>`),
because the profile in Oracle and the lake is day 1's. If a day stops, the
job that failed is named, its log is under `.state/artio-orchestra/agent-logs`,
and `./estate.sh status` shows what each container is using.
