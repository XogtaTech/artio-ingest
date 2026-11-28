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

| Phase | Up | Stopped | VM | Host |
|---|---|---|---|---|
| 1 | Artio Orchestra's Postgres, MinIO + Iceberg catalog, observability, Artio Orchestra (host) | everything else | 1.3 GB | 0.3 GB |
| 2 | phase 1 + Oracle + Artio Keyring (pair + artio-keyringd, capped at 6 GB) | Artio Custody, branch Postgres | 6.8 GB | 3.0 GB (artio-extract) |
| 3 | phase 1 + Artio Custody (8 containers) | Oracle, Artio Keyring, branch Postgres | 2.0 GB | 1.0 GB (artio-decode + extract) |
| 4 | phase 1 + branch Postgres | Oracle, Artio Keyring, Artio Custody | 2.4 GB | 3.5 GB (artio-etl) |
| 5 | phase 1 | everything else | 1.3 GB | — |
| 0 | nothing | everything, Artio Orchestra included | 0 | 0 |

`estate.sh status` shows the same table for the live machine; `estate.sh
purge` is the only command that deletes anything.

Footprints are the measured idle figures from this run: artio-keyringd 2.9 GB
with its 22M-key index, Oracle 2.2 GB, the branch Postgres 1.1 GB, MinIO
and the catalog 0.8 GB, Artio Custody 0.6 GB, Artio Keyring's Postgres pair 0.35 GB,
observability 0.3 GB, Artio Orchestra's Postgres 0.15 GB. Not part of the demo and
never started by the reconciler: the artio-test stack, DB2, MSSQL, the Vault
rig.

## The DAG carries the lifecycle

`artio-orchestra/register.py` registers the estate transitions as jobs and makes the
work depend on them:

    estate-phase-2 → ingest-customer-profile → oracle-day2-changes → (ingest-customer-profile again: the watermark delta)
                  → estate-phase-3 → ingest-card-txn (a file watch: one run per file that lands; the contract archives the file)
                  → estate-phase-4 → ingest-branch → etl-branch-performance
                                   → etl-customer-txn-summary
                                   → etl-customer-dim-scd2-day1 → etl-customer-dim-scd2-day2
                  → estate-phase-5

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

The SCD2 day-1 job names its snapshot as `@first-append`, resolved by
`run-job.sh` at run time to the snapshot the day-1 load wrote, because that
id does not exist when the job is registered.

## From nothing

Everything was cleared, so the sources are rebuilt first. Oracle and the
branch Postgres are loaded by hand once; the feed files are generated once.

    ./estate.sh 2                                   # Artio Orchestra (+console), lake, metrics, Marquez, authoring UI, Oracle, Artio Keyring
    ./oracle/load.sh 10000000                       # the profile table (≈150 s); then ./estate.sh 2 again so the API sees KYC_DSN
    go build -o .state/gen-txn ./gen-txn
    ./.state/gen-txn -rows 10000000 -day 1 -data .state/data/day1.dat -copybook .state/data/card_txn.cpy
    ./.state/gen-txn -rows 2000000  -day 2 -data .state/data/day2.dat -copybook .state/data/card_txn.cpy
    ./setup.sh                                      # the tools, the Python environments, the consoles' packages
    ../../../artio-orchestra/.venv/bin/python artio-orchestra/register.py
    ../../artio-ingest-api/.venv/bin/python ui/journey.py ui/customer-profile-kyc.json evidence/ui/customer-profile-kyc contracts/customer-profile-kyc.yaml
    # the card contract once estate-phase-3 has run (Artio Custody up), with a file in .state/landing to sample;
    # the branch contract once estate-phase-4 has
    # (docker exec -i artio-src-pg psql -U artio -d sourcedb < postgres/branches.sql first)
    ../../artio-ingest-api/.venv/bin/python artio-orchestra/console.py evidence/artio-orchestra estate-phase-2 ingest-customer-profile oracle-day2-changes \
        ingest-customer-profile-daily estate-phase-3 \
        # then drop each day's feed file into .state/landing and watch ingest-card-txn run for it; archive-card-feed after
        estate-phase-4 ingest-branch etl-customer-txn-summary etl-branch-performance \
        etl-customer-dim-scd2-day1 etl-customer-dim-scd2-day2 estate-phase-5

Then the evidence:

    ../../artio-ingest-api/.venv/bin/python artio-orchestra/console.py evidence/artio-orchestra         # overview, jobs, environments, lineage, runs
    ../../artio-ingest-api/.venv/bin/python evidence.py observability evidence/observability
    ../../artio-ingest-api/.venv/bin/python evidence.py lineage evidence/lineage
    ./estate.sh 0

`GUIDE.md` is the same sequence as it was actually run, with the screenshot
at every step.

## Why the order

Phase 2 before 3: the two largest services, Oracle and Artio Keyring, must be gone
before Artio Custody's eight containers start, and Artio Keyring's day-2 re-encryption
is the load that proved the heap policy. Phase 3 before 4: the feed must be
in `raw.card_txn` before the summaries read it. Phase 4 last among the
loads: artio-etl is the largest host process, and it runs when the VM is at
its lightest. Peak VM use in any phase is under 7 GB, so the Docker Desktop
memory setting can drop from 16 GB to 10 GB and hand the difference to the
host, where artio-extract and artio-etl run.
