# Platform demonstration: Artio Ingest ingests, artio-etl aggregates, Artio Orchestra orchestrates

One retail-banking estate, end to end, on one machine, and in the later
runs on EKS and GKE as well. Four sources, four protected ingestions
authored in the Artio Ingest UI (`contracts/`), four ETL pipelines in artio-etl
(`etl/`), all of it registered as jobs in Artio Orchestra and run from Artio Orchestra's
console. Every number below was measured here, on the second complete run;
the third run and the cloud runs follow further down, and the evidence
directory holds the screenshots, run manifests and governance bundles that
back them.

## The estate

| Source | What | Where | Rows |
|---|---|---|---|
| KYC customer profile | 50 columns: names, DOB, SSN, ID document, contact details, address, employment, KYC status, risk, branch, segment | Oracle Free (`artio-src-oracle`, schema `KYC`) | 10,000,000 |
| Card transactions | 100-field fixed-length EBCDIC (cp037) with COMP-3 amounts, described by a COBOL copybook: customer id, Luhn-valid PAN, merchant id/name/MCC/city, terminal, auth, response, amounts, flags | mainframe feed as files, day 1 and day 2 | 10,000,000 + 2,000,000 |
| Branch lookup | 60 branches over 5 regions | Postgres (`artio-src-pg`) | 60 |

A fourth source joined in the third run: digital-banking customer events
(logins, balance views, transfers, card controls, support chats) as JSON on
the Kafka topic `retail.customer-events` (`artio-src-kafka`, broker on
9094), one business day per run from `gen-events/`, ingested by the
`customer-events` contract into `raw.customer_event`.

Generators, DDL, loaders: `gen-customers/`, `gen-txn/`, `gen-events/`,
`oracle/`, `postgres/`. The Oracle load runs through SQL*Loader in direct
path from generated CSV chunks; the feed is written straight to EBCDIC by
the generator that also emits its copybook, so the two cannot drift.

## Layout

| Path | What |
|---|---|
| `run-all.sh` | the whole demo in one unattended command, every choice an option (`--sources`, `--sets`, `--days`, `--customers`, `--accept-db2-licence`, `--with-hadoop-dr`; `--help`), ending with a summary of every step |
| `docker/` | the same demo in one container: `docker run` and nothing on the machine but Docker (`docker/README.md`) |
| `estate.sh` | the estate as phases; starts what a phase needs and stops the rest |
| `keys/` | `keys.sh`, key management between business days: Artio Custody's card-number key rotated, one customer erased by crypto-shredding in Artio Keyring, Keyring's KEK rotated |
| `ehr/` | the EHR set: `ehr.sh` runs 18 EMR tables in any of 13 source kinds (234 pipelines) as Orchestra jobs into `bank-lake`; `ehr.py` loads the engines and makes the scale run's UI-authored contracts this demo's |
| `day.sh` | one business day on this machine: the sources brought to the day, the day started, its control files dropped, every run printed until gold |
| `catalogs/` | where `bank-lake`, the lake every contract and pipeline names, is: `local.json` this machine's, `clouds.json` the three clouds; one file per environment, read by artio-run, artio-etl and the authoring API |
| `setup.sh` | once per machine: the demo's host ports, the tools the jobs run into `~/.artio/bin`, the Python environments (artio-orchestra, artio-ingest-api, the EHR set's) and the classifier's model, the three consoles' npm packages and the browser the journeys click with |
| `env.sh` | sourced before anything runs: the environment every tool reads, no value in it |
| `vault/` | the estate's HashiCorp Vault: `up.sh`, `put.sh`, `env.sh`, `seed.sh`, `down.sh`, `policy.hcl` |
| `artio-orchestra/` | `up.sh` / `down.sh` (Artio Orchestra on this machine), `up-cloud.sh` / `down-cloud.sh` (this machine's agent against a master on EKS), `register.py`, `run-job.sh`, `run-job-eks.sh`, `console.py`, one Artio Orchestra context file per contract |
| `contracts/`, `etl/` | the four Artio Ingest contracts; the four artio-etl pipelines (the same files in every cloud: each names `bank-lake`), the probe pipelines, each cloud pod's `catalogs.<cloud>.json` and `connections.<cloud>.json` |
| `ui/` | `journey.py` and `etl-journey.py`, which author a contract or a pipeline in a real browser and photograph every step |
| `cloud/` | what the multi-cloud runs need, by cloud, and `cloud/artio/` for the Iceberg replication Jobs (`cloud/README.md`) |
| `evidence/`, `evidence.py` | the screenshots, manifests, bundles and rendered tables; `evidence.py` photographs the tables, the dashboards and the lineage |
| `GUIDE.md`, `RUNBOOK.md`, `PLAN-cloud.md`, `dist/` | the third run's guide, the memory runbook, the cloud plan; `dist/build.py` renders `GUIDE.md` itself to PDF, so the distributed document and the repository's are one file |
| `.state/` | git-ignored: generated keys, the Vault's store and AppRole ids, run state, the landing directory, `target` |

## Running it

`./run-all.sh` runs everything below from nothing, unattended, and
`./run-all.sh --sources postgres --sets bank --days 1 --customers 10000` is
the quickest run that still shows every part. At its end it shows one customer and
one card as the bank has them and as they are in the lake (`look.py`).
`docker/README.md` runs the same in one container. The rest of this section is the pieces it runs.

`estate.sh <phase>` brings the machine to a phase and stops everything the
phase does not name: 1 is the constant plane (Artio Orchestra and its console, the
lake with its two REST catalogs, the observability stack, Marquez,
the estate's Vault, the authoring UIs of Artio Ingest and artio-etl); 2 adds the
bank's core database (Oracle, or Postgres when `run-all.sh --sources` leaves
Oracle out) and Artio Keyring; 3 Artio Custody; 4 the branch Postgres, the Kafka broker and
Artio Keyring; 5 is the constant plane without the authoring UIs; 0 nothing.
`estate.sh status` shows what is up and what it costs; `estate.sh purge`
is the only thing that deletes, and it keeps the Vault's store.

Every host port is chosen once by `setup.sh` (`ports.sh` lists them, about
forty, with their defaults): a port this machine already uses is moved to
the next free one, and the choices are kept in `.state/ports.env`, which
every script, compose file, contract and job reads. The ports named below
are the defaults. GUIDE.md section 1 has the details, and the steps for a
Mac, Linux and Windows (WSL 2).

`. ./env.sh` before running anything by hand. It generates the FPE key
once into `.state/fpe.env`, reads the core database's DSN that
`oracle/load.sh` (or `postgres/load.sh`) wrote,
points the tools at Artio Custody's batch door, Artio Keyring, the lake, the
Pushgateway, the collector and Marquez, and exports the artio-run AppRole
so `vault:` references resolve. The target is `ARTIO_TARGET` or, absent
that, `.state/target`: `echo aws > .state/target` and every run from then
on, the Agent's included, carries that cloud's secret from Vault; `aws gcp`
loads both with the first as primary.

Artio Custody's batch door is tok-tokenize's https listener, inside its
test environment's networks. The estate's forwarder (`tok-batch-fwd`) is
the client of that link: it verifies tok-tokenize's certificate and name
against the test environment's own CA, presents a client certificate that
CA signed (tokenize refuses a caller without one), and serves the door on
127.0.0.1 only, which is why `env.sh` sets `ARTIO_ALLOW_LOOPBACK_HTTP=1`.

Every Artio tool reads a secret `NAME` from the owner-only file `NAME_FILE`
names and refuses the plain variable unless told `-allow-env-secrets` (or
`ARTIO_ALLOW_ENV_SECRETS=1`); the demo does not tell them. So the last thing
`env.sh` does is `secret-files.sh`: each secret it gathered (the FPE key, the
source DSNs, the lake properties, the Keyring token, the AppRole secret_id,
whatever a cloud target's Vault secret added) is written to
`.state/secrets/<NAME>`, mode 600, exported as `NAME_FILE`, and `NAME` is
unset. `artio_secret NAME` reads either form back for the demo's own
scripts. Artio Keyring's daemon gets its secrets as files in the
`artio-keyring-cred` volume, Artio Orchestra its DSN as
`.state/artio-orchestra/postgres-dsn`, and Artio Custody's test environment
writes its own. The cloud SDK variables (`AWS_SECRET_ACCESS_KEY`,
`AZURE_CLIENT_SECRET`) stay variables: the SDKs read them themselves. The
one place the demo passes `-allow-env-secrets` is the cloud DR daemon
(`cloud/artio/daemon.yaml`, `job.yaml`), whose config expands two of those
same SDK variables.

`vault/up.sh` starts the Vault (file storage under `.state/vault`,
initialised once, unsealed on every start, port `ARTIO_VAULT_PORT`, 18300 by default) with
the policy `artio-demo` and the AppRoles `artio-run`, `artio-ship` and
`artio-etl`; `vault/put.sh <path> <key>...` writes a secret's keys under
`secret/artio/<path>`, prompted and never echoed; `vault/seed.sh` moves the
demo's own dev values (the Oracle and branch DSNs, the lake properties, the
Artio Keyring capability) into it; `. vault/env.sh cloud/<cloud>` exports one
secret's keys into the shell for the tools that read their credentials from
the environment (`cloud/README.md`).

`artio-orchestra/up.sh` runs Artio Orchestra's Master API on `ARTIO_ORCHESTRA_PORT` (8080 by default), the scheduler, the outcome
consumer and the Agent `mac-host-agent` (environment `platform-demo`) as
host processes over the Postgres bus on `ARTIO_ORCHESTRA_DB_PORT` (5455), pids under `.state/artio-orchestra/`;
it expects the artio-orchestra repository beside this one (`ARTIO_ORCHESTRA_REPO`) with a venv
(`ARTIO_ORCHESTRA_VENV`). It grants the administrator role through the role header
(`ARTIO_ORCHESTRA_ADMIN_ROLE=admin`, `ARTIO_ORCHESTRA_HEADER_TRUST=true`), which
`register.py` needs to create environments; that is sound only because the API binds
127.0.0.1 for the one person at this machine. It refuses to start if its port is taken. `artio-orchestra/up-cloud.sh` is the cloud shape: the master,
scheduler and consumer on EKS (`cloud/aws/deploy.sh`), two `kubectl`
port-forwards (the bus on 5439, the master's API on 8080) and this
machine's agent against them, so the console and `register.py` see the
master where the local one was; `artio-orchestra/down-cloud.sh` stops the agent and
the forwards.

`python3 artio-orchestra/register.py [master url]` (the tools from `ARTIO_BIN`,
else `~/.artio/bin`, which `./setup.sh` fills, else `PATH`) registers the project's resources, environments and the
jobs with their schedules and dependencies; it is idempotent and brings an
existing job to this file's definition. The ingestions are released by
control files in `.state/landing/` (`<source>_*.ctl`), the estate jobs by
Run now, and each ETL job by the jobs it depends on. Three variables place
the ETL: `ARTIO_ORCHESTRA_ETL_ENVIRONMENT` (default `platform-demo`; `aws-eks` or
`gcp-gke` sends the ETL jobs to that cluster's agent, running
`artio-orchestra/run-job-eks.sh` from the agent image), `ARTIO_ORCHESTRA_ETL_ALSO`
(`"gcp-gke:gcp"` registers every ETL job again as `<job>-gcp` in a second
cloud) and `ARTIO_ORCHESTRA_ETL_PRIMARY` (the environment whose ETL jobs are enabled
today; every other cloud's are disabled and the estate's phases wait on
its builds). `artio-orchestra/run-job.sh <kind> ...` is what each job runs on this
machine: `estate <phase>`, `ingest <contract>`, `etl <pipeline>`,
`oracle-day2`, `oracle-schema`, `archive <contract>`.
`python3 artio-orchestra/console.py <shots dir> [job id ...]` presses Run now in a
real browser and photographs the run; `python3 ui/journey.py
ui/<pipeline>.json evidence/ui/<pipeline> contracts/<pipeline>.yaml` authors
a contract the same way.

`cloud/` holds, by cloud, what the runs on AWS and GCP need: the IAM policy
and the EKS deployment (`cloud/aws/`), the GKE deployment (`cloud/gcp/`),
a note on Azure, and `cloud/artio/` with the Artio DR configuration and the
Kubernetes Jobs that replicate silver and gold between the two lakes
(`deploy-gke.sh` AWS to GCP, `deploy-eks.sh` GCP to AWS, `run.sh` the first
pass from this machine). Every script there reads its credentials from
Vault through `vault/env.sh` and prints none.

## Ingestion (Artio Ingest)

The three contracts were authored in the Artio Ingest UI, in a real browser, with a
screenshot at every step (`evidence/ui/<pipeline>/`). The classifier proposed
what it could; a reviewer declared the rest by hand and accepted each
decision. `artio-run validate` ran inside the page. The contracts it wrote
are in `contracts/`.

| Pipeline | Protection declared | Destination |
|---|---|---|
| customer-profile-kyc | FIRST_NAME, MIDDLE_NAME, LAST_NAME, DOB, ADDR_LINE1 → **encrypt** under the customer's own Artio Keyring key (erasable per person); SSN, ID_DOC_NUMBER → **fpe**; EMAIL → **pseudonymize** (joinable); PHONE_* → **mask** keep 4; POSTAL_CD → mask keep 3; CITY not classified (on its own, not personal data). One job: its first run is the full load, every later run the watermark delta, and `mode=full` from Artio Orchestra a reload | `raw.customer_profile`, upsert on CUSTOMER_ID, watermark UPDATED_TS |
| card-txn | card_number → **vault-token** through Artio Custody's batch door; customer_id not classified (an internal surrogate key, and the join key). One contract for the feed: its source is the landing pattern `.state/landing/card_txn_*.dat`, each run takes the oldest file the contract has not ingested, and the contract's `archive_to` moves the file out of the landing directory as the last step of a successful run. Artio Orchestra runs it on arrival: the job's schedule is a file watch, not a clock | `raw.card_txn`, direct-ingest append |
| branch-lookup | manager_email → **pseudonymize**; manager_name → **encrypt** under the branch's own key; phone → **mask** keep 4 | `raw.branch`, upsert on branch_code |

What a downstream reader sees of the profile (`etl/probe_customer.pipeline.json`):

```
CUSTOMER_ID,FIRST_NAME,LAST_NAME,DOB,SSN,EMAIL,PHONE_MOBILE,ADDR_LINE1,POSTAL_CD,CITY,BRANCH_CODE
1,enc:dek-qqlg89NcBdcr:HlyHq3…,enc:dek-qqlg89NcBdcr:TQ57xW…,enc:dek-qqlg89NcBdcr:FxCGOE…,947178415,psn_37d16dc33e9b1668742f,••••••0158,enc:dek-qqlg89NcBdcr:cCIXCC…,••• 5P7,Edmonton,BR056
2,enc:dek-LcJtjiBv3JrH:JzCrrx…,enc:dek-LcJtjiBv3JrH:M7XzXA…,enc:dek-LcJtjiBv3JrH:xjKT6y…,583988692,psn_23ae9d452136b8009c94,••••••8535,enc:dek-LcJtjiBv3JrH:yOAAGB…,••• 3W7,Hamilton,BR001
```

A different key per customer; the SSN keeps its shape; the pseudonym joins;
the phone keeps its last four.

### Measured

Every run was started from Artio Orchestra's console; the numbers are from the run
manifests under `.state/runs/` and the console's own run records.

| Run (from Artio Orchestra) | Rows | Values protected | Wall |
|---|---|---|---|
| ingest-customer-profile, day 1 full load | 10,000,000 | 116,667,359 — 46,667,359 encrypted through Artio Keyring (one key per customer, minted as it went), 20,000,000 FPE, 10,000,000 pseudonymised, 40,000,000 masked | 448 s |
| ingest-customer-profile, second run (100,000 profiles changed in Oracle; the watermark delta) | 100,000 | 1,166,637 | 82 s |
| ingest-customer-profile, third run, nothing new | 0 | 0 | 10 s |
| ingest-customer-profile with `mode=full` (a reload on request) | 10,000,000 | 116,667,359 (46,667,359 re-encrypted under existing keys) | 1,392 s (the host under memory pressure; keyring held 1.2 GB) |
| ingest-card-txn, day 1 (released by the file's arrival) | 10,000,000 | 10,000,000 PANs through Artio Custody | 285 s |
| ingest-card-txn, day 2 (arrival) | 2,000,000 | 2,000,000 PANs | 51 s |
| ingest-card-txn, day 3 (arrival; archived by the contract at the end) | 500,000 | 500,000 PANs | 11 s |
| ingest-customer-profile, released by a control file (`mode=incremental`, nothing new) | 0 | 0 | 5 s |
| ingest-customer-profile, day-5 close by control file; the marker renamed `.used` by the Agent afterwards | 0 | 0 | 5 s |
| ingest-card-txn, day 5 (released by its control file; digest and count checked; data and marker archived) | 500,000 | 500,000 PANs | 16 s |
| ingest-card-txn, day 6 (control file with size, sha256 and count; all three reconciled and recorded) | 500,000 | 500,000 PANs | 16 s |
| ingest-card-txn, day 7 (control file one record short; refused after the extract, before the load) | 0 loaded | 0 | 14 s |
| ingest-card-txn, day 8 (control file's business_date stamped as a new `business_date` column; the table gained it by additive evolution) | 500,000 | 500,000 PANs | 15 s |
| ingest-card-txn, day 9 (the business day is the run's nominal window in Marquez and a field of the evidence bundle) | 500,000 | 500,000 PANs | 16 s |
| ingest-branch | 60 | 0 (classified, in the clear) | 2 s |

Artio Keyring finished the day-1 load at 1.04 GB under a 6 GB cap, with the
memory policy from the earlier run in force; the same load had killed it
at 12 GB before that policy existed.

## Aggregation (artio-etl)

`etl/` holds the pipelines and the catalogs files; they read the protected
Iceberg tables through the same catalog artio-load wrote to. Today there
are four (`digital_engagement` joined in the third run), every pipeline names
one catalog, `bank-lake`, which `catalogs/local.json` makes this machine's lake
and each cloud's pod reads from its own `etl/catalogs.<cloud>.json`, and the customer dimension is written to
`silver.customer_dim`; the tables below are from the second run, when it
was `gold.customer_dim`.

| Pipeline | What | Target |
|---|---|---|
| customer_txn_summary | per customer: purchase count, amount, average and largest ticket; returns; declines | `gold.customer_txn_summary` (overwrite) |
| branch_performance | the feed joined to the branch lookup from Postgres, per branch and region: count, net amount, average ticket, distinct customers | `gold.branch_performance` (overwrite) |
| customer_dim_scd2 | the profile as a historized dimension: a move, a segment change or a closure closes the open version and opens a new one, effective from UPDATED_TS; day 1 reads the pinned day-1 snapshot, day 2 the changed rows | `gold.customer_dim` (scd2) |

| Pipeline (run from Artio Orchestra) | Read | Wrote | Wall |
|---|---|---|---|
| customer_txn_summary | 12,000,000 transactions | `gold.customer_txn_summary`, 6,340,550 customers (overwrite) | 61 s |
| branch_performance | 12,000,000 transactions, 60 branches (Postgres, live) | `gold.branch_performance`, 60 rows (overwrite) | 19 s |
| customer_dim_scd2, day 1 (pinned to the day-1 snapshot) | 10,000,000 profiles | `gold.customer_dim`, 10,000,000 versions opened (merge-on-read, Iceberg v2) | 123 s, artio-etl 5.0 GB peak |
| customer_dim_scd2, day 2 (`since=2026-09-02`) | 100,000 changed profiles | 93,315 versions closed and 93,315 opened; 6,685 unchanged on the tracked columns | 502 s |

`evidence/tables/` holds a rendered sample of every table, as a reader sees
it: the protected profile, the tokenised feed, both summaries, and three
customers' two versions each in the dimension.

## Orchestration (Artio Orchestra)

Artio Orchestra's Master API, scheduler, outcome consumer and one Agent run on this
machine over its Postgres bus (`artio-orchestra/up.sh`); the Agent executes each job's
command as a local process, which is what makes `localhost` mean the
services above. The jobs, their schedules and their dependencies are
registered by `artio-orchestra/register.py`; `artio-orchestra/run-job.sh` is what each job runs
here, `artio-orchestra/run-job-eks.sh` what an ETL job runs on a cluster's agent.
The graph also carries the estate's lifecycle: `estate-phase-N` jobs run
`estate.sh`, which starts what a phase needs and stops what it does not, and
the work of each phase depends on its estate job while the next estate job
depends on that work — so Oracle and Artio Keyring are stopped by the DAG the
moment the last load that needs them has succeeded, and every estate job
holds the same unit resource so no two transitions overlap (`RUNBOOK.md`).
Runs were started with **Run now** in Artio Orchestra's console in a real browser
(`artio-orchestra/console.py`), and every artio-run carries a Artio Orchestra execution context
and writes a governance evidence bundle (`evidence/runs/<pipeline>/`).

Two things about Artio Orchestra shaped the day. A manual run is not an override: it
waits in the request queue until the job's dependencies have a successful
latest run, so the SCD2 day-1 build could not start until the full customer
load had itself succeeded from the console. And a job's launch spec is read
at dispatch, so a correction to it (the binary directory, below) took effect
on the waiting request without re-submitting it.

The complete run history follows, failures included, because the failures
are where the findings came from. Each failed run names its cause.

Every run of the day, in order, as Artio Orchestra recorded it (`evidence/artio-orchestra/runs.txt`;
the console screenshots are beside it):

| Job | Started | Outcome | Wall | If it failed or was skipped, why |
|---|---|---|---|---|
| estate-phase-2 | 17:41:51Z | SUCCESS | 5 s |  |
| ingest-customer-profile | 17:56:46Z | SUCCESS | 448 s |  |
| oracle-day2-changes | 18:04:21Z | SUCCESS | 22 s |  |
| ingest-customer-profile-daily | 18:04:52Z | SUCCESS | 82 s |  |
| estate-phase-3 | 18:07:25Z | FAILED | 15 s | the Docker VM could not open the Desktop folder to build Artio Custody (finding 3) |
| estate-phase-3 | 18:11:28Z | SUCCESS | 292 s |  |
| ingest-card-txn-day1 | 18:19:25Z | SUCCESS | 280 s |  |
| ingest-card-txn-day2 | 18:24:16Z | SUCCESS | 52 s |  |
| estate-phase-4 | 18:26:38Z | SUCCESS | 7 s |  |
| ingest-branch | 18:28:04Z | SUCCESS | 2 s |  |
| etl-customer-txn-summary | 18:28:12Z | SUCCESS | 61 s |  |
| etl-branch-performance | 18:29:19Z | SUCCESS | 19 s |  |
| etl-customer-dim-scd2-day1 | 18:29:47Z | FAILED | 47 s | stack overflow building a ten-million-term key filter (finding 1) |
| etl-customer-dim-scd2-day1 | 19:00:42Z | SUCCESS | 123 s |  |
| etl-customer-dim-scd2-day2 | 19:02:46Z | SUCCESS | 502 s |  |
| estate-phase-2 | 19:14:41Z | SUCCESS | 1211 s | the work took a minute; the job's shell lingered as the restarted API's parent (finding 4) |
| ingest-customer-profile-daily | 19:34:58Z | SUCCESS | 10 s |  |
| estate-phase-5 | 19:35:17Z | SUCCESS | 7 s |  |
| estate-phase-3 | 20:38:02Z | SUCCESS | 127 s |  |
| ingest-card-txn | 20:47:09Z | FAILED | 30 s | Artio Custody's batch door gone: its dev-mode Vault had been restarted (finding 7) |
| ingest-card-txn | 20:48:02Z | RUNNING |  |  |
| ingest-card-txn | 20:52:39Z | SKIPPED | 0 s | a second watcher for the same job, or nothing arrived in time |
| ingest-card-txn | 20:52:44Z | SUCCESS | 287 s |  |
| ingest-card-txn | 20:59:26Z | SKIPPED | 0 s | a second watcher for the same job, or nothing arrived in time |
| ingest-card-txn | 20:59:35Z | SUCCESS | 53 s |  |
| ingest-card-txn | 21:12:32Z | SKIPPED | 0 s | a second watcher for the same job, or nothing arrived in time |
| ingest-card-txn | 21:19:53Z | SUCCESS | 2 s | the watch released on files the ledger already held: an empty run |
| ingest-card-txn | 21:26:35Z | SUCCESS | 14 s |  |
| estate-phase-2 | 21:51:40Z | SUCCESS | 15 s |  |
| estate-phase-5 | 21:51:40Z | SUCCESS | 6 s |  |
| estate-phase-2 | 21:51:41Z | SUCCESS | 15 s |  |
| ingest-customer-profile | 21:51:41Z | FAILED | 2 s | Oracle stopped under it: a stale phase-5 request from a killed console ran alongside (finding 7) |
| estate-phase-5 | 22:01:48Z | SUCCESS | 7 s |  |
| ingest-customer-profile | 22:01:48Z | FAILED | 1 s |  |
| estate-phase-2 | 22:02:52Z | SUCCESS | 16 s |  |
| ingest-customer-profile | 22:03:15Z | SUCCESS | 1394 s |  |
| estate-phase-5 | 22:27:13Z | SUCCESS | 6 s |  |
| ingest-customer-profile | 22:54:13Z | SUCCESS | 6 s |  |
| estate-phase-3 | 22:55:09Z | SUCCESS | 111 s |  |
| ingest-card-txn | 22:57:28Z | SUCCESS | 17 s | released by the watcher the Agent already held, which predated the schedule change and still watched card_txn_*.dat: day 4 ingested without a marker (finding 9) |
| ingest-card-txn | 22:57:52Z | FAILED | 1 s | the marker watcher fired next; the data file it named had just been archived by the run above |
| ingest-card-txn | 22:58:51Z | SUCCESS | 17 s |  |
| estate-phase-5 | 23:03:18Z | SUCCESS | 6 s |  |
| estate-phase-2 | 23:12:02Z | SUCCESS | 17 s |  |
| ingest-customer-profile | 23:14:29Z | SUCCESS | 5 s | released by customer_profile_2026-09-05.ctl; the Agent renamed it .used afterwards |
| estate-phase-5 | 23:15:31Z | SUCCESS | 6 s |  |
| estate-phase-3 | 23:20:07Z | FAILED | 67 s | custody: the testenv reseed exited 1 after succeeding (finding 12); the console browser that clicked it was also killed by host memory pressure |
| estate-phase-3 | 23:22:18Z | FAILED | 2 s | the same reseed exit (finding 12) |
| estate-phase-3 | 23:24:26Z | SUCCESS | 4 s |  |
| ingest-card-txn | 23:40:01Z | SUCCESS | 16 s | day 6: size, sha256 and count reconciled |
| ingest-card-txn | 23:40:45Z | FAILED | 14 s | day 7: the marker said 499,999 records, the file held 500,000; refused after the extract, before the load |
| estate-phase-2 | 23:41:54Z | SUCCESS | 14 s |  |
| ingest-customer-profile | 23:44:50Z | SUCCESS | 4 s | profile close promising 0 changes; reconciled |
| ingest-customer-profile | 23:47:46Z | SUCCESS | 3 s | profile close with effective_date 2026-09-07; the manifest carries it as the business date |
| estate-phase-5 | 23:48:31Z | SUCCESS | 6 s |  |
| estate-phase-3 | 23:54:28Z | SUCCESS | 69 s |  |
| ingest-card-txn | 23:59:25Z | FAILED | 25 s | day 8, first try: Artio Custody's vault had exited at start behind a healthy gateway (finding 13); "vault unreachable: EOF" at record 8,192 |
| ingest-card-txn | 00:01:46Z | SUCCESS | 15 s | day 8: business_date from the control file stamped as a new column; the table gained it by additive evolution |
| estate-phase-5 | 00:03:28Z | SUCCESS | 6 s |  |

## What the run found, and what changed because of it

This is the second complete run. The first (kept in git history) found the
Artio Keyring memory policy, the parameter expansion, the snapshot pin, the
bounded decode sample, the Oracle watermark literal and the zero-row day.
Running it again from nothing, with the estate in phases and Artio Orchestra carrying
the lifecycle, found these:

1. **A ten-million-key merge overflowed the stack** (`artio-etl` 7a2a11e).
   The SCD2 day-1 build chained the batch's keys with OR one row at a time,
   and iceberg-go's expression visitor recurses per term. A single-column
   key is now one IN over the distinct values, a composite key a balanced
   tree, and a table with no snapshot is not scanned at all. Day 1 then
   built 10,000,000 versions in 123 s.
2. **Unquoted placeholders failed at planning** (`artio-etl` a6fc2a3).
   `CUSTOMER_ID IN (${ids})` was compiled before parameters were expanded.
   Expansion now runs first, on a copy of the document.
3. **The Docker VM lost the Desktop folder.** macOS privacy denied the
   Virtualization VM the Desktop folder mid-day; Artio Custody's environment,
   which bind-mounts its repository to build its shard tools, could not
   start. `estate.sh` detects a repository the VM cannot open and builds
   from a worktree of the same commit under `~/.artio/src`. The lasting fix
   is a click in System Settings, and the guide says so.
4. **A daemon started from a job kept the job open.** `cd … && nohup cmd &`
   backgrounds the whole list, so a forked copy of the estate script
   survived as the daemon's parent and held the Agent's output pipe: the
   phase-2 transition showed RUNNING for twenty minutes after it finished.
   Daemons are now started as `( cd …; exec nohup cmd ) &` with their
   descriptors on files.
5. **An invalid OpenLineage producer** (`artio` dd5cdb2). The Artio Orchestra
   context's `component_version` was written into the producer URI verbatim
   and had spaces in it; Marquez answered 500 and the customer runs' lineage
   was lost until a later run re-emitted it. artio-run now refuses such a
   context at load, naming the field.
6. **Artio Orchestra's Master could not be installed** (`artio-orchestra` 4b6bc86): a hard
   dependency on a package no index served. The bundle parser falls back to
   an in-repo implementation; the package is an extra.
7. **A feed is an event, not two contracts** (`artio` 6f4f1e3, 448b178; `artio-orchestra` d11e993, 6c6701b, e5f59bb, 046776b). The first run had a
   contract per day of the card feed and a Run now per day. Now a file
   source names a landing pattern, each run takes the oldest file the
   contract's ledger does not hold, and the contract's `archive_to` moves it
   out of the landing directory when the run succeeds. Artio Orchestra's schedule for
   the job is a file watch: the Agent holds the dispatched job until a new
   file has landed and sat still, runs it with the file in
   `ARTIO_ORCHESTRA_WATCH_FILES`, and keeps one watcher per job. Getting there found
   four things in Artio Orchestra: the watch fired on "a file exists" and told the job
   nothing; a held dispatch was re-checked only when its bus lease expired
   (five minutes); `max_concurrent` had never counted anything, because the
   Master never populated running jobs; and marking a watcher RUNNING made
   it the job's latest outcome and stalled its dependents, which is why the
   Master now tracks in-flight dispatches separately and a watcher is
   silent. Two more surfaced on the way: two watchers of one job held at
   the Agent skipped each other every cycle and starved the bus
   (`artio-orchestra` c7a91bf), and a table added to a Postgres component's
   migration never reached a running database until the component's
   version was bumped (`artio-orchestra` d6ae172); and the Postgres bus, which
   commits offsets as a contiguous prefix, redelivered every record it had
   acknowledged above a held dispatch — the consumer processed the same
   finished record every cycle and never reached anything newer
   (`artio-orchestra` a95662b). Artio Custody's dev-mode Vault, stopped
   and started by the estate, came back empty; its test environment now
   keeps its keys and reseeds (`artio-custody` 05183c7).
8. **A table load is one job with a mode** (`artio-orchestra` 046776b, `artio`
   448b178). Run now takes parameters; `mode=full` reloads, anything else
   continues from the watermark, and the first run is the full load because
   there is nothing to continue from.
9. **The event is the control file** (`artio-orchestra` 121907a, `artio` 50c5578). A
   feed in practice is the data file followed by a marker whose arrival
   means complete, and the marker carries what the run needs. A watch on
   the marker (`marker: json`) hands its fields to the job as
   `ARTIO_ORCHESTRA_PARAM_*`; artio-run reads the same file through
   `ARTIO_ORCHESTRA_MARKER_FILE`, takes the data file it names, checks the digest
   and record count it promises, and archives it with the data. The same
   mechanism releases the table load: a control file that names the mode
   and the business date. Because the marker names the file, the run does
   not depend on the landing folder being tidy, and archiving stays a
   contract choice (`archive_to`) rather than a requirement of the trigger.
   Day 4 is on record as two runs: the watcher the Agent already held
   predated the schedule change and still carried the old `card_txn_*.dat`
   pattern, so a schedule change reaches the next watcher, not the one in
   hand. Day 5 is the clean run. A marker whose run succeeded is renamed
   `<name>.used` by the Agent (`artio-orchestra` e7143f0) unless the job archived it
   first, so the landing folder records what was taken and a restarted
   Agent does not release it again; a failed run leaves its marker alone.
   What a marker may promise is optional and reconciled: `records`,
   `bytes`, and any of `sha256`/`md5`/`sha1`/`crc32` (or `checksum` with
   `algorithm`); every check is on the run manifest with expected and
   actual, on success and on failure, and a table load's marker can carry
   the count too. The marker's `business_date` (or `effective_date`) is the
   run's effective date: `${run.business_date}` in computed columns, recorded
   on the manifest with its source, usable in a table source's query, and
   stamped on the landed rows by the card contract's added `business_date`
   column with additive schema evolution, and reported outward by every run
   as lineage's nominal window and a field of the Artio Orchestra evidence bundle
   (`artio` 55e16c8, 8eafd3d, e85cc5f).
   artio-etl does not carry it: a pipeline that wants the day declares an
   ordinary parameter and `run-job.sh` forwards Artio Orchestra's `ARTIO_ORCHESTRA_PARAM_*` as
   `--param`, which is how the day-8 probe read five rows.
10. **artio-etl was invisible in Grafana** (`artio-etl` 72f8a92). artio-run
   pushed its runs to the Pushgateway and artio-etl pushed nothing, so the
   day's aggregation had no dashboard. Each run now pushes last-run gauges
   (outcome, duration, rows read and written, what a merge did), and the
   `artio-etl pipelines` dashboard reads them; `artio-etl metrics` replays a
   manifest for a gateway that was away.
11. **Host memory is the ceiling now, not the VM.** artio-etl peaked at
   5.0 GB building the dimension; the authoring API (a 1 GB classifier
   model) and a headless browser were killed under the pressure. The phases
   keep the VM under 7 GB; the host side of phase 4 deserves the same care.

12. **Artio Custody's restore exited 1 after succeeding** (`artio-custody` 0c43059).
   Found when phase 3 failed three times in a row with nothing in the log
   after `up authoring`: the testenv's reseed script ended with a listing
   that grepped for an indent docker had already trimmed from its
   `--format` output, and `pipefail` turned the empty match into exit 1,
   which `set -e` in the reconciler made a failed phase. The listing is
   indented after the grep now, and an empty one is allowed.

13. **Artio Custody reported ready in front of a dead vault** (`artio-custody`
   9c1e669, `estate.sh`). The token vault refuses to start unless
   synchronous replication is being enforced; started a second after its
   primary, the standby was not yet streaming, tokenize exited, and the
   gateway answered health in front of nothing. Day 8's first run reached
   the batch door and got "vault unreachable: EOF" at record 8,192. The
   reseed now waits for the standby to stream before starting the services,
   and the reconciler starts tokenize again if it has exited and waits on
   the batch door the extracts actually use, not only the gateway.

## Reproducing

    ./oracle/load.sh 10000000              # the profile table
    go run ./gen-txn -rows 10000000 -day 1 ...   # its own module, beside the extract
    ./postgres/branches.sql                # via psql into artio-src-pg
    . ./env.sh                             # secrets in .state/, never here
    python3 ui/journey.py ui/<pipeline>.json evidence/ui/<pipeline> contracts/<pipeline>.yaml
    ./setup.sh                                       # the tools, the venvs, the consoles' packages
    ./artio-orchestra/up.sh                          # Master API, scheduler, outcome consumer, one Agent
    python3 artio-orchestra/register.py
    python3 artio-orchestra/console.py evidence/artio-orchestra <job id>

## Third run: bronze, silver and gold on the business day

Started from nothing again, with every ingestion a full daily snapshot
partitioned by the control file's `business_date`, the customer dimension
built as SCD2 from those snapshots, and the gold tables on top; three
business days, driven by Artio Orchestra. The guide is `GUIDE.md`; the two runs
before it are in `GUIDE-previous.md`.

What this run added to the platform before a row moved:

- **artio-load `snapshot`** (`artio` 6ef0256): a load that owns one
  partition of its table — created with an identity partition on the
  column the first time, the day's rows replaced and the files added in one
  commit after that.
- **`load.mode: snapshot` with `partition_by`** in artio-run contracts, the
  authoring API and the UI (`artio` 6ef0256).
- **`artio-extract sql -add`** (`artio` 31eef45): constant columns on a
  table extract, which only the file path had; found when day 1's profile
  snapshot failed with "flag provided but not defined: -add".
- **A dependent run inherits its upstream's parameters** (`artio-orchestra`
  bf49844): the Agent reports every `ARTIO_ORCHESTRA_PARAM_*` in its outcome, the
  scheduler keeps them, and a dependent dispatch carries them.
- **A dependency-only job runs once per upstream completion** (`artio-orchestra`
  61f171e): its slot is the moment its latest dependency last finished,
  not the clock; before this such jobs had to be manual.
- **`load.overwriteFilter`** in artio-etl (`artio-etl` a552a29): an
  overwrite that owns only the rows its filter names, so a gold table keeps
  every other day's.

Findings during the run:

1. **A SQL extract with an added column read as schema drift** (`artio`
   35db94c). The new `-add` put the added column into the manifest's
   fields, so the run's fingerprint no longer matched the contract's, which
   is over the source columns; the file path had always kept the two apart.
   Day 1's first profile snapshot did 317 s of extraction before the check
   refused it. The added columns now ride in the file and not in the
   manifest's fields.
2. **The purge was not a purge** (`estate.sh`, `marquez.sh`). `./estate.sh
   purge` began with phase 0; a stop that failed there ended the script
   under `set -e` before any volume or the state directory was touched, so
   the "fresh" estate came back with 65 Artio Orchestra runs, Marquez's lineage and
   the lake's old tables — day 1's snapshot met `raw.customer_profile`
   unpartitioned, with six snapshots from the run before. Two more things
   hid behind it: Artio Orchestra's Postgres and Marquez's database keep their data in
   anonymous volumes that `docker rm -f` leaves behind. The purge now
   continues past a failed phase 0, removes those containers with `-v`,
   prunes dangling volumes, and the run started from nothing a second time.
3. **An inherited note became four parameters** (`artio-orchestra/run-job.sh`).
   The first SCD2 run received the control file's note, "day-1 close: the
   full KYC profile snapshot…", through the parameter hand-off, and the
   script's word-splitting loop turned it into `--param close:=close:` and
   friends. Harmless to artio-etl, which ignores parameters nobody names,
   but wrong: the environment is read a line at a time now and each value
   stays whole.
4. **The card contract had never needed `create_if_absent`** (`contracts/
   card-txn.yaml`). Its table had existed since the first run; from nothing,
   the first snapshot was refused for want of a table. The contract says it
   now, as the other two always had.
5. **A pushed-down join filter named an alias the table did not have**
   (`artio-etl` 16800ad). The gold summary reads the silver dimension with
   `CUSTOMER_ID` aliased to `customer_id` to join the card feed; the planner
   pushed a clause on the key into the dimension's scan in the exposed name,
   and the Iceberg scan panicked binding `customer_id` against
   `CUSTOMER_ID`. Both spellings resolve to the source column now.
6. **The SCD2 merge scanned its superseded rows once per incoming row**
   (`artio-etl` 9819598). Day 1's build, all inserts, took 135 s; day 2's
   first real merge had not committed after forty minutes at five cores.
   A sample of the process showed the time in key-string building and the
   garbage collector: for every unchanged incoming row the merge asked
   whether its key was among the open rows being replaced by scanning the
   supersede frame, rebuilding each row's key as an Iceberg expression on
   the way — ten million rows times a hundred thousand. The keys being
   superseded are a set now, and a row's signature is built without an
   expression. The build was stopped and run again on the fixed engine.
7. **A merge in progress ignores a stop** (`artio-etl`, open). SIGTERM
   closes artio-etl's cursors through its context, but the SCD2 merge loop
   never looks at the context, so the day-2 build carried on for eight
   minutes after it was told to stop, holding Artio Orchestra's one-run-at-a-time
   slot and the rerun behind it; it took SIGKILL. The merge should check
   for cancellation between rows.
8. **One dependency completing was taken for the day starting again**
   (`artio-orchestra` ee76b48). The first version of the dependency slot fired a job
   when the latest of its dependencies completed. On day 2 the rebuilt
   dimension released the customer summary before the card feed had run,
   the summary's completion released phase 5, and phase 5 stopped Artio Custody
   under the day-2 card feed: "vault unreachable" at record 8,192, from
   the estate's own hand this time. Every dependency must now have
   completed since the job's own last outcome.

What the second pass — authoring everything in the UIs — found and
changed:

9. **A connection saved in the page was "no connection" at write time**
   (`artio` 74de265). The API kept a new connection in memory and the
   contract render opened the store fresh from disk. The render uses the
   API's live store now.
10. **The editor could not say what the engine could do** (`artio-etl`
    f38e589, 523a488, 08bc71b). Block filters, run parameters and an
    overwrite's filter had no place in the inspector or the schema; the
    editor also had no control plane to save to outside production. All
    three edit now, the schema allows the filter, and a directory-backed
    control plane answers the editor's contract with artio-etl judging
    every save.
11. **A contract authored against a full catalog is not the contract that
    runs from nothing**. With last night's tables still in the lake the UI
    never offered *Create it on the first run*, and the contract it wrote
    would have been refused by the first load after the purge. The tables
    were dropped and the three contracts authored again against an empty
    catalog.

12. **Phase 4 stopped Artio Keyring under a contract that encrypts** (`estate.sh`).
    The branch contract, now protecting its manager's name under the
    branch's key, met "connection refused" from Artio Keyring on its first run:
    phase 4 had been "branch Postgres up, everything else stopped" since
    the days when the branch master went in the clear. A phase is defined
    by what its contracts need; phase 4 keeps Artio Keyring now.

13. **An inherited value outranked the control file** (`artio-orchestra` 225caca).
    Day 3's branch performance ran for 2026-09-02: the estate jobs pass
    parameters down the chain, and a watch job's environment put those
    inherited values above the control file that had just released it.
    Inherited parameters are marked as such now and sit lowest; the
    control file, then the run's own request, outrank them. The day-3
    branch performance was run again by hand with the right day.

14. **The UI could not find its own contracts** (`artio` discovery). The
    API's draft store lives in the state directory the purge wipes, so the
    drafts authored before the purge were gone; the contracts were on disk,
    and *Open existing* did not list them because discovery scanned a fixed
    test bed rather than the deployment's browse roots. It scans the browse
    roots first now, and day 4's edits started from the files.

15. **Re-classifying a contract forgot the reviewer's decisions** (`artio`
    UI). On day 4 the profile contract was edited after its table changed;
    running the classifier again replaced every decision with the
    classifier's proposals, and the four columns the reviewer had declared
    by hand — DOB and address encrypted, the ID document format-preserved,
    the postal code masked — came out of the edit unprotected, as did the
    card feed's customer_id classification. The classify step now keeps
    every decision for a column the source still has and takes proposals
    only for columns without one; the edits were run again. A contract
    edit that can silently drop a protection is the kind of fault this
    platform exists to prevent, and the UI was the place it lived.

16. **Artio Keyring refused to re-onboard an erased subject** (by design, and
    it stopped the day). Customer 97 was erased on day 3; the day-4
    snapshot from Oracle still carried the customer, and the extract
    stopped at the first column to be encrypted under that subject:
    `keyring: subject customer:97 was erased at 2026-09-04T12:50:11Z`. That
    is the right answer — an erasure that could be undone by the next
    snapshot is no erasure — and the wrong place for the bank to learn
    that its system of record had not acted on the deletion request. The
    source deleted the customer and the day was run again; the dimension
    closes the customer's version by absence. Whether a contract should be
    able to say *skip the row* or *write the protected fields as null*
    instead of stopping is a policy question for the product, not one
    the demo answers.

17. **The estate closed on day 4 before the branch feed had landed**
    (`artio-orchestra`). Phase 5 waits for both gold tables. The day-3 branch
    performance had been re-run by hand (finding 13) *after* day 3's
    close, so when the day-4 customer summary completed, both
    dependencies were newer than phase 5's last run and it fired — and
    stopped the branch Postgres four seconds before the branch control
    file arrived. Dependencies carry the parameters a dependent run
    inherits, and two that disagree on `business_date` are not the same
    day: the slot now needs them to agree. Day 4 was finished by reopening
    phase 4 by hand, landing the branch file again, and closing by hand,
    since the close had already spent the day's summary.

18. **A column added by schema evolution read back as null** (`artio-load`).
    The day-4 profile snapshot landed `LOYALTY_TIER` and the card feed
    `auth_channel`; both were in the table schemas (schema 1, one column
    added, the retired one kept) and both read as null from every row of
    the new partition. The files this loader commits carry no Iceberg
    field ids, so readers resolve columns through the table's name
    mapping, which iceberg-go writes once at the first commit from the
    schema of that moment; a column added later was in the schema and not
    in the mapping. No engine reported anything: the values were simply
    absent. The loader now brings the mapping up to the schema before
    every commit, and day 4 was run again. The schema-evolution probe is
    what caught it, and it stays in the evidence for every day from now
    on.

19. **The erased customer's last version closed on the zero date**
    (`artio-etl`). A version deleted by absence from a snapshot ends at the
    snapshot instant, which arrives as the text of the `business_date`
    parameter; written as it came into the date column `effective_to`, it
    became 0001-01-01. The instant is now converted to the column's kind.
    The dimension was rebuilt from its four partitions so the record reads
    right: customer 97's last version closed on 2026-09-04, deleted.

20. **The card feed's new column was read as a different column**
    (`artio-extract`, `artio-load`). With finding 18 fixed, the profile's
    new column read correctly and the card feed's still did not. The
    unload path stamps Iceberg field ids into its Parquet by position,
    which agrees with the table for the file the table was created from
    and with nothing after the source gains a column in the middle: a
    reader trusts a file's ids over the name mapping, so on day 4
    `auth_channel` (id 41 in the file) was read as `ref_code_01` (id 41 on
    the table), every reference code after it as its neighbour, and the
    new column as null. The loader had a comment saying it refuses a file
    whose ids disagree with the table's; it did not. It does now
    (`FIELD_ID_MISMATCH`), the unload path writes no ids, and the day-4
    card partition was landed a third time. The schema-evolution probe
    caught this one too; a probe that only counted rows would not have.

21. **A stream's schema could not be read before its columns were typed**
    (`artio` UI). Read schema was off for a Kafka source until every column
    had been named by hand, on the grounds that a topic cannot be re-read
    to discover them — true of a run, whose columns must be the contract's,
    and beside the point for the person writing that contract, who has to
    see the messages first. The classifier was already sampling the topic
    for its values. Read schema now samples the topic the way a run reads
    it (`artio-extract kafka -emit json`), fills the columns, and the
    reviewer keeps, renames or removes them; the run still reads only what
    the contract declares.

22. **The stream's first window was refused for the business-date column
    it was asked to carry** (`artio-extract`). The run passes the
    contract's added column to the extract as `-add`; the SQL and unload
    paths took it, the Kafka path did not know the flag, and the window
    stopped at usage text. The wrapper that stamps the business day on
    every row is one reader around another and never depended on the
    source; it now wraps the stream too, and the manifest's fields stay
    the source's. Before that, the run had wanted a Artio Orchestra context file for
    the contract that the three older sources had by hand; the stream got
    its own.

23. **A mirror's copy carried a different name from the primary's**
    (`artio-extract`). The first load into a second catalog over a mirror
    found the copy under `landed/branch.parquet` while the manifest, and
    the loader sent to the mirror, named `landed/branch/branch-lookup-<run>.parquet`,
    so the loader pushed the shard again. A mirror is a location now and
    the copy under it carries the primary's shard name: byte-identical and
    same-named, so a catalog told about the mirror finds each file where
    the manifest says it is, and the loader finds it already there. The
    extract's S3 sink also learned the platform's own S3 properties; it
    had taken the AWS environment alone and could not name a region for
    MinIO.

24. **The loader created the namespace before asking whether it existed**
    (`artio-load`, the first Glue pre-check). A principal allowed to use a
    Glue database and not to create one — the least privilege a governed
    catalog hands out — was refused with `AccessDeniedException` on a
    database that already existed, because the create came first and its
    refusal was not "exists". The namespace is checked before it is
    created.

25. **A column the contract added was not evolved into the table**
    (`artio-load`, the Glue evolution pre-check). Drift is judged against
    the manifest's source fields, and the columns the contract adds — the
    business day above all — are not among them; so a table that lacked
    one was never evolved for it, and the commit failed at the name
    mapping after the upload. The written file's columns are now compared
    with the table's before the load, and evolved under the contract's
    `schema_evolution`; with evolution off, the refusal names the columns
    and the setting, before anything is uploaded.

26. **artio-etl could not read a Glue table from its catalog properties
    alone** (`artio-etl`). A Glue catalog resolves its tables' files through
    the AWS SDK's own configuration, not the catalog properties, so a
    catalogs file that named the region and the keys by reference from
    Vault still read "region was not a valid DNS name" at the first
    manifest. The catalog's properties now seed the SDK's environment when
    nothing is there; a pod with a role keeps its own.

27. **A contract re-pointed at another catalog kept its old endpoint**
    (`artio` API). Opening a contract loads its provider and endpoint onto
    the draft as the job's own values, and those won over the catalog the
    reviewer then picked — the card contract came out naming the Glue
    catalog's landed prefix and the local REST catalog's endpoint. A named
    catalog now wins over the job's own provider and endpoint; the job's
    values still carry a draft that names no catalog. The landed prefix
    stays the job's, since it is per pipeline. Beside it, the editor
    journey had no edit mode: it created a second pipeline under a saved
    name and the control plane refused the save as a conflict, which is
    the control plane being right.

28. **The first cloud snapshot was refused at its first shard** (`artio-load`).
    Ten million rows extracted and protected in eight minutes, the table
    created in Glue, and the first upload refused with "region was not a
    valid DNS name": the loader's object writer, like artio-etl's reader
    (finding 26), took its region from the AWS environment, which the Artio Orchestra
    agent does not have, rather than from the catalog properties the
    contract carries by reference. The loader now seeds the SDK from the
    catalog's properties; and the estate gained its target switch,
    `.state/target`, so every run's environment carries the chosen cloud's
    secret from Vault. The pre-check had passed because the shell that ran
    it had the environment. The day was run again from the control file.

29. **The first cloud dimension build was refused at the namespace**
    (`artio-etl`). The same shape as finding 24 on the writing side:
    artio-etl's Iceberg target created the namespace before asking whether
    it existed, and the demo's principal may use `silver` but not make
    databases. Asked first now; the build was requested again by hand,
    since its dependency had completed before the failure.

30. **Phase 2 of cloud day 2 failed in the estate script** (the demo).
    The helper that exports a cloud's secret from Vault into the
    environment derived the demo directory from the sourcing script's
    path, which is right at a shell and wrong when `estate.sh` sources
    `env.sh`; it looked for the AppRole ids one directory up and the
    authoring API never started. It takes the directory `env.sh` already
    knows. The phase was requested again.

31. **The cluster had no nodes for an hour** (the account, not the
    platform). Three nodegroups sat in "creating" and vanished or failed;
    the demo user could not see EC2 to say why, and the account owner's
    console finally could: `The specified instance type is not eligible
    for Free Tier`. The account is on the Free Tier plan, which lets only
    free-tier instance types launch, and `t3.large` is not one. The
    eligible list has `m7i-flex.large` on it — two vCPUs, eight gigabytes
    — which is more than the demo needs, so Run 2 runs on two of those
    and nothing about its shape changes. An hour to learn the name of an
    instance type; the account, not the platform.

32. **The EBS driver had no credentials on a cluster without an OIDC
    provider** (the account's shape, again). Its controller pods cannot
    borrow the node's role through the instance metadata service — the
    hop limit stops a pod — and with no OIDC provider they have no web
    identity either, so every volume stayed pending and the master's
    state disk with it. A Pod Identity association on the driver's
    service account, as the agent already had, is what a cluster in this
    shape needs; noted in `cloud/aws/README.md` so the next cluster gets
    it on the first day.

33. **The images were built for the wrong machine** (the demo). Built on
    this laptop, they were arm64; the nodes are x86, and the master's
    containers died at `exec format error`. Every image is built for
    linux/amd64 now, whatever machine builds it, and the Dockerfiles say so.

34. **The master chart's SQLite backend and its three pods** (`artio-orchestra`, the
    chart). With `storageBackend: sqlite` the chart's control pod, its
    outcome consumer and its notifier each opened the same file on one
    ReadWriteOnce volume, and none could: `unable to open database file`.
    The demo's master runs on `postgres`, every durable thing in the
    cluster's Postgres as the laptop's master does, which is what the
    chart's own README recommends for more than one pod; the notifier
    also refuses an empty channel map, and gets an inert channel.

35. **The workers' health probes and a small node** (`artio-orchestra`, the charts).
    Every Artio Orchestra worker answers its readiness and liveness probes with a
    Python program that reads a heartbeat file; the kubelet's default gives a
    probe one second, and starting an interpreter on an m7i-flex.large took
    longer, so the scheduler, the notifier and the outcome consumer were
    killed every two minutes as healthy processes (`Completed`, exit 0). The
    charts now set the probes' timeout from a value, `health.probeTimeoutSeconds`,
    five seconds by default.

36. **One heartbeat per child reference** (`artio-orchestra`, the master). The master
    keeps an agent's heartbeat under its *child Airflow reference*, not its
    agent id; two agents with the reference `none` share one row, and the
    laptop's, reporting every five seconds, hid the cluster's. The EKS agent
    reports under its own reference (`eks`, `childAirflowRef` in its values).
    The identity of a heartbeat ought to be the agent.

37. **The day's changes after the schema change** (`platform-demo`,
    `oracle/day2.sh`). The job that applies a day's KYC changes loaded its
    staging table through the original control file, which still named
    `PREFERRED_LANG`; on day 5, the first day after that column was
    retired, SQL*Loader refused. The script now asks the table which columns
    it has and skips the file's field for a column that is gone — the
    source-side simulation has to follow the source's schema the way the
    contract did.

38. **An identity scheme the broker does not know stops the scheduler**
    (`artio-orchestra`, the master; `platform-demo`, `register.py`). The EKS
    environment was registered with a runtime identity of a made-up scheme
    (`eks-pod-identity://…`); the API accepted it, and the first dispatch
    into that environment raised inside the scheduler's loop, every cycle,
    with no run recorded and nothing on the runs page — the day simply stopped
    after the profile ingest. The environment now names the role under
    `irsa:`, one of the four schemes the broker serves (`irsa`, `gke-wi`,
    `azure-wi`, `spiffe`). The API ought to refuse a scheme the broker cannot
    mint at registration, and the scheduler ought to fail the run, not the loop.

39. **The first job on the cluster's pod** (`platform-demo`,
    `artio-orchestra/run-job-eks.sh`). It reached the pod, printed its line and failed
    in 241 ms on `mkdir … evidence/etl: Read-only file system` — the runner
    copied from the laptop's still made an evidence directory beside the
    code, and the agent's image is read-only by the chart's security
    context. A pod's evidence is its log, which the agent ships to the
    master; the line is gone.

40. **An inherited parameter is a sentence** (`platform-demo`,
    `artio-orchestra/run-job-eks.sh`). The ETL job inherits its dependency's
    parameters, and the profile ingest's include the control file's note —
    "day-5 close: the full KYC profile snapshot is ready to be read". The
    pod's runner split the environment on whitespace and handed artio-etl
    `--param the=the --param full=full …`. It now passes each parameter as
    one argument, whatever it holds; the laptop's runner never had the
    problem because it reads the same values in a different way.

41. **Ten million rows in a pod** (`platform-demo`, `artio-orchestra/run-job-eks.sh`,
    `cloud/aws/agent-values.yaml`). The SCD2 build over the day's full
    snapshot was killed at the container's 6 GiB limit — twice, because the
    agent's lease re-delivered the same dispatch to the restarted pod. The
    laptop's run had the machine's memory and never spilled. artio-etl takes
    the memory it may use and spills its joins to disk under it; the pod's
    runner now gives it 4 GiB and the pod's scratch space, and the agent asks
    the scheduler for 4 Gi so it lands where that exists.

42. **Two agents, one dispatch topic** (`artio-orchestra`, the agent). A project's
    work goes on one topic and every agent of the project reads all of it;
    an agent that reads another agent's dispatch raises (`work targets
    eks-agent, not mac-host-agent`), retries it with backoff and finally
    dead-letters it. With two agents, each of the day's dispatches becomes a
    dead letter for the agent it was not for. Nothing is lost — the right
    agent runs it — but the dead-letter topic is noise, and with many agents
    the noise is quadratic. An agent ought to acknowledge, not fail, work
    addressed to another; better, the target belongs in the topic or the
    key.

43. **The write held the frame twice** (`artio-etl`, `internal/targets`).
    Bounding the joins' memory and telling the Go runtime the pod's ceiling
    did not save the SCD2 build: the pod peaked at 6.9 GB against a 6.8 GiB
    limit three more times, while a dry run of the same day on the laptop
    peaked at 4.8 GB. The difference was the write: the merge built one Arrow
    record for the whole outgoing frame — ten million rows as the frame and
    again as Arrow — before handing it to the table. Writes now stream the
    frame in records of a million rows built one at a time, and creating a
    table takes its schema from the fields without building a record at all.
    The laptop never noticed because it had the memory to spare.

44. **The merge held the whole dimension** (`artio-etl`, `internal/targets`,
    `internal/sources`). The batched write was not enough either: the pod
    still peaked at 6.9 GB. A history merge read every open row of the
    dimension into one frame — ten million rows of seventeen columns — to
    compare them with the ten million incoming ones, and the laptop's dry
    run never showed it because a dry run stops before the merge. The scan
    now hands the merge one Arrow batch at a time and the merge keeps only
    the rows it closes; the table itself is never held. What a laptop with
    memory to spare hides, a pod with a limit finds.

45. **The history merge streams** (`artio-etl`, `internal/targets`,
    `internal/runner`). Walking the open rows in batches still peaked at
    6.5 GB, because the incoming day was still whole and so were the merge's
    key maps. A history merge is a join by key, and the engine's grace join
    already knew how to do a join without holding either side: both sides are
    now partitioned by key onto the run's spill directory as they stream
    past — the day as it arrives from the source, the open rows as the
    table's scan yields them — and each partition is merged with only its
    two halves resident, the result spilled again and read back into the
    table a batch at a time. What stays in memory is one partition of each
    side, the rows the merge supersedes and one partition's key maps. The
    runner hands an ungated Iceberg target its stream instead of a collected
    frame, so appends and overwrites stream too. Memory now follows
    `-memory`, not the size of the day — on the laptop as much as in the pod.

The cloud passes are recorded the same way: the four days on S3 under Glue
from this machine in `evidence/cloud/runs-day1..4.txt`, and day 5 under
the master on EKS — the ETL in the cluster's pod, the rest here — in
`evidence/cloud/runs-day5.txt`, with the pod's own run logs and the
cluster's pods and nodes under `evidence/cloud/eks/`; and day 6, every
ingestion to S3 and GCS at once with a commit into Glue and one into
BigLake, in `evidence/cloud/runs-day6.txt` and
`evidence/multi/day6-two-clouds.txt`; and day 6's ETL run a second time
on GKE against BigLake, the gold the same to the cent, in
`evidence/cloud/runs-day6-gke.txt` and `evidence/cloud/gke-day6/`; and
the whole lake replicated from Glue over S3 to BigLake over GCS by Artio
DR's Iceberg replicator, every snapshot of every table, in
`evidence/cloud/replica/`.

46. **A browse that forgot the Vault** (`artio-ingest-api`, `catalogbrowse.py`).
    Registering the BigLake catalog in the UI went through, but browsing it
    answered "Unsupported warehouse name format. Provided:" — nothing. The
    API resolved a catalog's properties for a browse only when the reference
    was `env:`; a `vault:` reference, which every cloud catalog in this demo
    carries, was dropped, and Glue had never noticed because its region came
    from the environment anyway. The browse now resolves whatever scheme the
    reference names, the way the contract run already did.

47. **A token as a property** (`artio-load`, `artio-etl`, the REST catalog
    library). Google's Iceberg REST catalog takes an OAuth2 bearer token, and
    the library accepts `token` as a catalog property — and ignores it when a
    catalog is loaded by name. Both tools open BigLake through the library's
    own options with a token source that refreshes itself, and hand the same
    key to the GCS file IO.

48. **`set --` in a sourced file** (`platform-demo`, `env.sh`). Loading
    two clouds' secrets at once, the environment file split its target list
    with `set --`, which replaces the positional parameters of the script
    that sourced it: the runner then handed artio-run `aws gcp` in place of
    the contract's path, and day 6's first ingestion failed in under a
    second with `unexpected argument "gcp"`. The words are now walked with
    parameter expansion and the arguments left alone. Sourcing is sharing a
    shell; a file meant to be sourced may set only what it is asked to.

49. **A bus on the internet** (`platform-demo`, `cloud/aws/k8s/bus-public.yaml`).
    For the GKE agent to serve the same master, the EKS bus got a public
    address through an NLB: password authentication as inside the cluster,
    and no TLS on the wire — the stock Postgres image carries no
    certificate. Acceptable for a demo whose bus holds dispatches and
    heartbeats and no data; a production bus would carry a certificate and
    every DSN `sslmode=verify-full`, or the agents would meet the master over
    a private link. Now it does: the bus is private unless `BUS_PUBLIC=1`
    with named source ranges, the server admits TLS sessions only, and
    the master and every agent verify the certificate and name
    (`cloud/aws/README.md`).

50. **An editor without its control plane** (`platform-demo`, `estate.sh`).
    Re-pointing the four pipelines at BigLake in the artio-etl editor failed
    at the first click: the picker listed nothing. The editor was up, the
    control plane it proxies to — the process that holds the pipelines and
    lets artio-etl judge a save — was not, because the estate's authoring
    plane never started it; it had been started by hand on the day the
    pipelines were first authored and had not survived. Both are the
    authoring plane's now, up and down with it.

51. **Autopilot's gigabyte** (`platform-demo`, `cloud/gcp/agent-values.yaml`).
    The first SCD2 build on GKE was evicted twice: "ephemeral local storage
    usage exceeds the total limit of containers 1Gi". Autopilot gives a pod
    one gigabyte of scratch unless it asks for more, and the streamed merge
    spills five to the pod's `/tmp` — the very thing that keeps it inside
    the memory limit. The agent now asks for 10 Gi of ephemeral storage.
    What EKS's node disk gave for free, Autopilot bills, which is fair, and
    caps, which has to be known: a pod that spills declares its scratch the
    way it declares its memory.

52. **One pod, three jobs** (`artio-orchestra`, the agent; `platform-demo`,
    `register.py`). The moment the GKE agent appeared, the scheduler
    released everything whose inputs were complete — the branch table, and
    after the dimension, the two gold builds together with a second
    dimension build the dependency rule owed it — and the agent ran every
    dispatch it was handed at once. Three artio-etl processes in a 6.8 GiB
    pod were killed together, and their leases brought them back together.
    A job's `max_concurrent` is per job, not per agent, and the agent has no
    ceiling of its own. The demo puts every cluster environment's ETL jobs
    on a scheduler resource of capacity one, `pod-<environment>`, so the
    master hands a pod one job at a time; an agent ought to be able to say
    how many it takes.

53. **A cancelled run is the latest run** (`artio-orchestra`, the master). Cancelling
    the three runs that had been killed together left the dimension job's
    latest run CANCELLED, and a manual Run now of the gold builds waited
    forever on a dependency whose latest run was not SUCCESS — though the
    run before it had built the dimension and nothing had changed since.
    The dimension was built again to unblock them. A cancellation of a
    duplicate ought not to count as the dependency's outcome; the last
    *completed* run is what a dependant should ask about.

54. **Where a registered table may live** (`artio-dr`, the Iceberg
    replicator; BigLake). The first register of a replicated table was
    refused: "Invalid metadata location … does not start with the expected
    prefix gs://…/warehouse/raw_replica/branch/metadata, or any of catalog
    locations". BigLake accepts a table's metadata only under its own
    warehouse, by namespace and table. The replicator therefore rewrites a
    table's location to where the *target* catalog wants it, and the rest
    of the bucket — the landed data files, which no catalog constrains —
    under a replica prefix. A replica is not a copy of a path; it is a table
    the other catalog owns.

55. **One name in two secrets** (`platform-demo`, Vault, `cloud/artio`).
    The replicator's first run on the cluster refused every table: "is not
    in the source bucket". The GCP secret had been given a copy of the
    generic name `ARTIO_CLOUD_BUCKET` for convenience, so which bucket the
    name meant depended on which secret was loaded last, and the deploy
    script had loaded GCP's. The generic name now lives in one secret, the
    primary's; a cloud's own names are prefixed with the cloud. A name that
    two secrets both define is a race the operator runs by hand.

56. **A copy held whole** (`artio-dr`, the Iceberg replicator; Autopilot).
    Replicating the silver dimension from a Job on GKE was evicted: "the
    node was low on resource: memory … container was using 2.9 GB, request
    is 2Gi". The replicator reads each object whole and writes it whole,
    eight at a time, which is fine for a laptop and a lie to a scheduler
    that placed the pod by its request — and at four workers in 3 GiB the
    dimension's files still overflowed it, the target client buffering
    each object again. The copies now stream end to end, a chunk in
    memory per worker, the way the daemon's own object sink already copies
    from HDFS; the pod's request is what it uses.

57. **A tag a node remembered** (`platform-demo`, `cloud/artio`). A Job
    pulled `artio-drd:demo` and ran a binary from two builds earlier: the
    node had the tag cached and the pod's pull policy let it. The replicator
    then read a config it did not understand and asked for a bucket the
    file had named. Every image the demo reuses a tag for is pulled on each
    run now; a tag is a name, not a version.

58. **The estate followed one cloud** (`platform-demo`, `register.py`).
    With GCP made primary for day 8, the day would have stopped after the
    profile ingest: the estate's phase 3 waited on `etl-customer-dim-scd2`,
    the AWS build, which was disabled for the day; the GKE build,
    `etl-customer-dim-scd2-gcp`, was nobody's dependency. The estate's
    phases now wait on the primary cloud's builds, whichever cloud that is
    — the graph re-registered with the primary. A dependency names a job;
    which cloud runs the job is a property of the day.

59. **A schedule re-registered mid-day** (`artio-orchestra`, the scheduler;
    `platform-demo`, `register.py`). Re-registering the estate's phases for
    the primary switch (finding 58) while day 8's profile snapshot was
    being read gave the new schedules a first evaluation, and a
    dependency-only job's first slot is "the last time my dependencies
    finished" — which for phase 3 was the GKE dimension build of day 6.
    Phase 3 ran at once, stopped Oracle and Artio Keyring, and the extract in
    flight failed after 336 s; a gold build fired the same way for a day
    already built. A newly registered dependency-only schedule should start
    from now, not from history; until then, the graph is re-registered
    before a day starts, never during one.

60. **A repository per tool** (`platform-demo`, `cloud/artio/deploy-eks.sh`).
    The reverse replication's Job on EKS needed the replicator's image in
    ECR, and the demo user may push to the three repositories it was given
    and make none: `ecr:CreateRepository` was refused. The image goes under
    one of those it may push to, tagged by what it is, until an owner makes
    `artio-drd` its own. The least privilege that runs a demo is also the
    one that notices every new tool.

61. **A client that knew keys, not pods** (`artio-dr`, `internal/cloud`).
    The reverse replication's Job on EKS signed every Glue call with an
    empty key: "The security token included in the request is invalid".
    The daemon's own S3 and Glue clients are hand-rolled, and they read
    static keys from the config and nothing else — a pod under Pod
    Identity or IRSA has no keys; it has a credentials endpoint and a token
    file. The clients now resolve credentials the way the SDK's chain
    does for those two cases, so the same config runs from a laptop with
    keys and from a pod with none.

62. **A compiler under emulation** (`artio-dr`, `Dockerfile`;
    `platform-demo`, `cloud/artio`). The replicator's image failed to build
    one time in three with no message from the build and, on the fourth
    look, `compile: signal: segmentation fault` — Go's compiler running
    amd64 under CPU emulation on this machine's buildx builder. The image
    now takes a binary cross-compiled here, which Go does natively, and
    copies it in; nothing is compiled under emulation. The agent images
    still are, and have not crashed, which is luck rather than design.

63. **What MinIO forgave** (`artio-dr`, `internal/cloud`). The reverse
    replication's first write to S3 was refused: "There were headers
    present in the request which were not signed: content-md5". The
    daemon's S3 client sends a Content-MD5 with every upload so the store
    verifies what it received, but it signed each request as it was built
    and added the header afterwards, so the signature never covered it —
    which MinIO in the test harness and the in-process fake both accepted,
    and S3 itself does not. Signing now happens when the request is sent,
    covering whatever the caller added, and a test pins it. A compatible
    store is a fine place to develop and a poor place to be certain.

64. **What a disabled job remembers** (`artio-orchestra`, `master/scheduler_loop.py`).
    Finding 59 had the observation and the wrong lesson. Day 9 began with
    the primary switched back to AWS before anything else moved, and the
    AWS ETL jobs fired at once all the same — the SCD2 build on a day-8
    feed, then phase 3 on the SCD2 build, stopping Oracle under the day-9
    extract. A job that only waits on others runs once per completion of
    what it waits for: its slot is the moment its dependencies last
    finished, and the ledger's claim on that slot is what makes it once.
    While the job was disabled nothing claimed the slot, so enabling it
    was, to the scheduler, a slot come due. A slot that comes due while
    the job is disabled is now settled as skipped, and enabling a job is
    no longer a request to catch up on the day it sat out. The register
    ordering of finding 59 was a superstition that happened to hold once.

65. **The master's rolling update on a cluster with no room** (`artio-orchestra`,
    `deploy/helm/master`; `cloud/aws/master-values.yaml`). The chart
    rolls the master on Postgres, where a second replica can stand beside
    the first; on the demo's two nodes the new pod sat Pending, cpu and
    memory both short, while the old kept running the day. The same as the
    agent's rollout earlier, and the same cure: `master.updateStrategy`
    now overrides the backend's default, and the demo sets Recreate. A
    chart's sensible default assumes a cluster with headroom.

66. **An agent on a port-forward** (`platform-demo`, `artio-orchestra/up-cloud.sh`).
    This machine's agent reaches the bus on the cluster through a kubectl
    port-forward. At 21:53 the forward reported "lost connection to pod",
    the agent's Postgres session died with it, the agent exited, and for
    the next quarter of an hour nothing on this machine ran: day 9's phase
    2 sat dispatched on the bus with no one to take it. The restart script
    then refused to run because the dead forward's pid file was still
    there. The script tolerates stale pids now; the bus's public listener
    (finding 49) was built for exactly this and the laptop's agent should
    be on it. A transport that is a developer's convenience is not one an
    agent should be left on.

67. **Where Polaris puts a namespace** (`platform-demo`, `cloud/azure`).
    The catalog was made with its base location a `warehouse/` directory
    of the container, the way the BigLake catalog was. Polaris then refused
    every namespace it would have created itself: "expected a location in
    `.../precheck/`, got `.../warehouse/precheck/`" — the location it
    derived for the namespace was under the container, not under the base,
    while the location it checked was under the base. With the base set to
    the container itself the two agree and the namespace is made. Whether
    the ADLS location parser drops the first path segment or the check
    reads a different property is Polaris's to say; the demo's catalogs on
    Azure have the container as their base.

68. **What the loader assumed of a catalog** (`artio-load`). Two habits the
    REST catalogs before Polaris had tolerated: a namespace created with a
    null property set, which Polaris reads as a custom, empty location and
    refuses, and the `catalog` browse subcommand handing iceberg-go the
    provider's name as the contract spells it (`polaris`) rather than the
    kind it is (`rest`), which every load already normalised. An empty map
    and one normalisation, found by a pre-check that takes four seconds.

69. **An identity the agent never had** (`platform-demo`, `artio-orchestra/up-cloud.sh`).
    Day 10's first profile ingest failed in three seconds: the extract was
    asked to mirror to ADLS, and the process had no Azure identity to do
    it with. This machine's agent inherits its environment from the shell
    that starts it, and that shell had sourced the AWS secret, as the day-5
    instructions said, and not the Azure one. The pods on EKS, GKE and AKS
    each carry their cloud's identity by construction; the laptop's agent
    carries whatever the operator remembered to source. The start script
    now says which clouds to source, and every cloud an ingestion lands in
    is one of them.

70. **Two masters for a quarter of an hour** (`platform-demo`, `estate.sh`).
    The estate's phase 3 brings Artio Orchestra up if its health check fails. On day
    10 the tunnel to the master on EKS had dropped, the check failed, and
    the phase started the local master and a local agent beside the cloud
    ones: two schedulers with the same schedules, one of them holding the
    card feed's dispatch for a control file that was about to land. Caught
    before the file landed because the day's driver lost the API too. The
    estate now records which master it runs under; in cloud mode a failed
    check re-opens the tunnel and starts nothing. A health check that
    cannot tell "gone" from "unreachable" should not be allowed to act.

71. **A connection that did not know it was dead** (`artio-orchestra`, `agent`;
    `platform-demo`, `cloud/*/deploy.sh`). The AKS agent reaches the bus
    on EKS through the public load balancer, which drops a connection that
    has been idle for a few minutes and tells neither end. The agent's
    execution store held one such connection through the hour before day
    11's first dispatch, used it, and the agent died on the first
    statement — five times, once per redelivery. Two fixes, both kept: TCP
    keepalives on the bus DSN wherever a load balancer is in the path, and
    a store that asks its connection whether it is alive before each use
    and replaces it when it is not. The GKE agent had the same connection
    and never sat idle long enough to find out.

72. **Two paths, one deprecated** (`platform-demo`, `cloud/databricks`).
    Unity Catalog's Iceberg REST endpoint has moved: everything under
    `/api/2.1/unity-catalog/iceberg/` answers 400 with a note to use
    `/api/2.1/unity-catalog/iceberg-rest/` instead. The catalog's name does
    not go in the path either; the server returns it as a `prefix`
    override in its config response and the client follows it. Both the
    demo and Artio DR had the old path written down, from documentation
    that was current when it was read.

73. **The property the client actually reads** (`platform-demo`;
    `artio-load` and `artio-etl` pass properties through untouched). A
    catalog whose OAuth token endpoint is not its own address needs that
    address named, and `iceberg-go` v0.6.0 reads it from
    `rest.authorization-url`. It ignores `oauth2-server-uri`, the name the
    Iceberg specification uses, and it never reads a static `token`
    property at all: `keyOauthToken` is defined and absent from the switch
    that maps properties to options. Polaris hid both, because its token
    endpoint is exactly the default the client falls back to. Unity's is
    Entra's, so it showed. A default that happens to be right is a bug
    waiting for the next catalog.

74. **What Unity would not say** (`platform-demo`; `third_party/iceberg-go`,
    `artio-load`). A commit to a managed Iceberg table in Unity Catalog
    answered `Could not process table operation. [ErrorCode: 2012]`, five
    hundred, no detail, with the request already stripped to a single
    add-snapshot and a set-snapshot-ref. Three causes, none of them
    guessable from the message, all found by bisecting the request against
    the live catalog. The Iceberg client truncates a string bound to
    sixteen *bytes* where Iceberg says code points, so a column of masked
    phone numbers beginning with a bullet produced a lower bound ending
    mid-character: every Go reader tolerates it and Databricks, reading
    bounds as UTF-8 on the Java side, refuses the commit. The table's
    files may not live under its own reported location, which for a
    managed table is the metadata subtree; they belong under the
    `write.data.path` the table advertises. And a commit that lands
    without Iceberg field ids in the Parquet is accepted and then
    unreadable: "Spark read schema expects field Ids". A catch-all error
    code is a catalog telling you it found three things wrong and would
    rather not say which.

75. **One snapshot at a time** (`platform-demo`, `artio-load`). Day 12's
    profile ingest reached Unity Catalog and was refused: "Adding multiple
    snapshots in a single update is not supported." A full daily snapshot
    replaces its own partition, which the Iceberg client does as a delete
    and an append inside one commit; Glue and BigLake take it, Unity takes
    one snapshot per commit and no more. So on Unity the same work is two
    commits, and the order is a choice with a cost either way: append then
    delete leaves a moment where the day is doubled, delete then append a
    moment where it is missing. The demo's other two clouds keep the
    atomic form. A catalog's limits are part of its contract, and this one
    is not in any document we read.

76. **A catalog that places its own tables** (`artio-dr`). Unity owns its
    managed tables: it creates them, it decides where their files live,
    and it will not register metadata a replicator wrote, which is how
    every replica until now was made. It says so itself, in the endpoints
    its configuration advertises, so the replicator asks rather than being
    told which catalog it faces. Two further things the files needed: the
    field ids their source did without, appended as a corrected footer
    rather than by re-encoding, so the manifest's sizes and offsets still
    describe the bytes they describe; and a string bound cut back to a
    whole character. And one refusal that was ours all along: every
    manifest this replicator ever wrote used Avro's canonical schema,
    which drops the field ids and the map logical type, so every one of
    them was malformed for a Java reader and only a Go reader had ever
    looked.

77. **A format version is a reader's contract** (`platform-demo`,
    `artio-dr`). Unity Catalog will not hold Iceberg delete files below
    format version 3, so the dimension's replica had to be version 3 to
    carry the dimension's history. Version 3 is not a free upgrade: Athena
    and Glue read to version 2 today, and Athena reading the same number
    as the other four engines is a claim this demo makes. Two consequences
    followed. The dimension is built copy-on-write everywhere now, so no
    delete file is ever written and nothing but that one historical
    replica needs version 3; the encoding was never chosen, it was the
    engine's default for a table that could hold deletes, and copy-on-write
    produces the identical dimension. And a replica no longer carries its
    source's version onto a target that already exists at a lower one,
    because a replication that quietly upgrades a table is a replication
    that stops a query engine reading it.

78. **A default that only bites through an old image** (`artio-etl`,
    `platform-demo`). The merge encoding resolved to merge-on-read whenever
    the table could hold delete files, so a pipeline that said nothing got
    the cheap write. Every pipeline said `copy-on-write` after finding 77 —
    but the GKE agent's image predated that edit, and day 2's dimension came
    out merge-on-read. Unity then refused the table outright, not the
    snapshot: a replica replays the lineage from its start, so one such
    write strands a table in one cloud permanently. The dimension was
    dropped and recomputed. The lesson is not about the image: a default
    that is safe only when every deployment is current is not a safe
    default, and the engine now resolves the unset strategy to
    copy-on-write at every format version, with merge-on-read reachable
    only by name.

79. **The image that could not be rebuilt** (`artio-etl`). Three separate
    failures in one day traced to stale container images, and the reason
    they were stale was one missing line: `artio-etl`'s `go.mod` replaces
    `apache/iceberg-go` with the patched fork under `artio-ingest/third_party`,
    and the Dockerfile copied `artio-ingest/artio-secrets` into the build context
    but not the fork. `go mod download` had failed ever since, so every
    rebuild was a silent no-op that left the previous image in place — one
    without Unity catalog support, months of changes behind. A build that
    cannot fail loudly will fail quietly instead.

80. **Near real-time is a volume statement, not a design property**
    (`artio-dr`). Day 3's dimension was built on AKS at 22:59:13, was in
    Glue at 22:59:16 and in BigLake at 22:59:24 — three and eleven seconds,
    with no trigger. That is true at this volume and misleading as a claim.
    A table's latency is the poll interval, plus the bytes divided by
    egress bandwidth out of the source cloud, plus a few catalog round
    trips; at demo size the first and last dominate and it looks instant,
    and at any real size only the middle term matters. Measured on this
    run, unturned, the pairs ran between 21 and 89 MB/s.

    What sets the bytes is worse than the bandwidth. Copy-on-write rewrites
    every data file holding a matched row, and `silver.customer_dim` is
    unpartitioned — 10.19 million records in four files — so a day that
    changed 93,288 customers rewrote and shipped all 10,186,548 records,
    1.16 GB, to each target: about 55 times the row versions the ETL
    produced, and 100% of a table for a 0.93% change. At ten times the
    rows the copy still fits the window; at a hundred times it does not,
    and the replica falls a day behind rather than seconds. The fix is
    partitioning or sorting so a day's updates are local, not a faster
    replicator — merge-on-read would ship 20 MB instead of 1.16 GB and is
    exactly what finding 77 gave up. `cloud/artio/README.md` carries the
    measurements and the arithmetic.

Every run of the three days, as Artio Orchestra recorded it (the fourth pass, on the
UI-authored contracts and pipelines; `evidence/artio-orchestra/runs.txt`):

| Job | Started | Outcome | Wall | If it failed or ran wrong, why |
|---|---|---|---|---|
| estate-phase-2 | 11:57:16Z | SUCCESS | 12 s |  |
| ingest-customer-profile | 12:00:48Z | SUCCESS | 445 s |  |
| etl-customer-dim-scd2 | 12:08:14Z | SUCCESS | 104 s |  |
| estate-phase-3 | 12:10:00Z | SUCCESS | 122 s |  |
| ingest-card-txn | 12:12:16Z | SUCCESS | 67 s |  |
| etl-customer-txn-summary | 12:13:26Z | SUCCESS | 14 s |  |
| estate-phase-4 | 12:13:26Z | SUCCESS | 10 s |  |
| ingest-branch | 12:13:48Z | FAILED | 6 s | day 1: Artio Keyring was stopped by phase 4 under a contract that encrypts (finding 12) |
| estate-phase-4 | 12:14:37Z | SUCCESS | 17 s | day 1: phase 4 again, now keeping Artio Keyring |
| ingest-branch | 12:15:07Z | SUCCESS | 1 s |  |
| etl-branch-performance | 12:15:09Z | SUCCESS | 5 s |  |
| estate-phase-5 | 12:15:16Z | SUCCESS | 5 s |  |
| estate-phase-2 | 12:25:56Z | SUCCESS | 18 s |  |
| oracle-day-changes | 12:26:17Z | SUCCESS | 37 s |  |
| ingest-customer-profile | 12:27:01Z | SUCCESS | 349 s |  |
| etl-customer-dim-scd2 | 12:32:52Z | SUCCESS | 134 s |  |
| estate-phase-3 | 12:35:06Z | SUCCESS | 24 s |  |
| ingest-card-txn | 12:35:38Z | SUCCESS | 61 s |  |
| estate-phase-4 | 12:36:40Z | SUCCESS | 26 s |  |
| etl-customer-txn-summary | 12:36:41Z | SUCCESS | 15 s |  |
| ingest-branch | 12:37:19Z | SUCCESS | 3 s |  |
| etl-branch-performance | 12:37:24Z | SUCCESS | 6 s |  |
| estate-phase-5 | 12:37:32Z | SUCCESS | 5 s |  |
| estate-phase-2 | 12:38:59Z | SUCCESS | 20 s |  |
| oracle-day-changes | 12:39:28Z | SUCCESS | 36 s |  |
| ingest-customer-profile | 12:40:13Z | SUCCESS | 340 s |  |
| etl-customer-dim-scd2 | 12:45:55Z | SUCCESS | 114 s |  |
| estate-phase-3 | 12:47:51Z | SUCCESS | 30 s |  |
| ingest-card-txn | 12:48:31Z | SUCCESS | 55 s |  |
| estate-phase-4 | 12:49:27Z | SUCCESS | 26 s |  |
| etl-customer-txn-summary | 12:49:28Z | SUCCESS | 16 s |  |
| ingest-branch | 12:50:07Z | SUCCESS | 3 s |  |
| etl-branch-performance | 12:50:08Z | SUCCESS | 5 s |  |
| estate-phase-5 | 12:50:14Z | SUCCESS | 4 s |  |
| etl-branch-performance | 12:53:54Z | SUCCESS | 4 s |  |

Day 4, as Artio Orchestra recorded it — the schema-evolution day, run three times
(findings 16 to 20; the dimension rebuilt from its four partitions after
finding 19, which is the four `etl-customer-dim-scd2` runs the operator
started, each followed by a phase 3 the dependency rule released):

| Job | Started | Outcome | Wall | If it failed or ran wrong, why |
|---|---|---|---|---|
| estate-phase-2 | 13:04:09Z | SUCCESS | 17 s |  |
| oracle-day-changes | 13:04:28Z | SUCCESS | 28 s |  |
| oracle-schema-change | 13:04:59Z | SUCCESS | 111 s |  |
| ingest-customer-profile | 13:37:31Z | FAILED | 4 s | Artio Keyring refused an erased subject (finding 16) |
| ingest-customer-profile | 13:51:48Z | SUCCESS | 350 s |  |
| etl-customer-dim-scd2 | 13:57:39Z | SUCCESS | 146 s |  |
| estate-phase-3 | 14:00:05Z | SUCCESS | 25 s |  |
| ingest-card-txn | 14:00:35Z | SUCCESS | 54 s |  |
| etl-customer-txn-summary | 14:01:32Z | SUCCESS | 14 s |  |
| estate-phase-4 | 14:01:32Z | SUCCESS | 21 s |  |
| estate-phase-5 | 14:01:55Z | SUCCESS | 4 s |  |
| ingest-branch | 14:02:06Z | FAILED | 1 s | the branch Postgres was down: phase 5 had fired early (finding 17) |
| estate-phase-4 | 14:04:44Z | SUCCESS | 16 s |  |
| ingest-branch | 14:07:15Z | SUCCESS | 1 s |  |
| etl-branch-performance | 14:14:44Z | SUCCESS | 4 s |  |
| estate-phase-5 | 14:14:55Z | SUCCESS | 5 s |  |
| estate-phase-2 | 14:16:59Z | SUCCESS | 17 s |  |
| ingest-customer-profile | 14:17:44Z | SUCCESS | 336 s |  |
| etl-customer-dim-scd2 | 14:23:20Z | SUCCESS | 139 s |  |
| estate-phase-3 | 14:25:40Z | SUCCESS | 26 s |  |
| ingest-card-txn | 14:26:16Z | FAILED | 1 s | the card data file had been archived by the first run; restored and re-landed |
| ingest-card-txn | 14:26:56Z | SUCCESS | 48 s |  |
| estate-phase-4 | 14:27:46Z | SUCCESS | 20 s |  |
| etl-customer-txn-summary | 14:27:46Z | SUCCESS | 14 s |  |
| ingest-branch | 14:28:20Z | SUCCESS | 1 s |  |
| etl-branch-performance | 14:28:22Z | SUCCESS | 4 s |  |
| estate-phase-5 | 14:28:29Z | SUCCESS | 4 s |  |
| etl-customer-dim-scd2 | 14:28:58Z | SUCCESS | 613 s |  |
| estate-phase-3 | 14:39:12Z | SUCCESS | 37 s |  |
| etl-customer-dim-scd2 | 14:39:20Z | SUCCESS | 137 s |  |
| estate-phase-3 | 14:41:39Z | SUCCESS | 9 s |  |
| etl-customer-dim-scd2 | 14:41:45Z | SUCCESS | 150 s |  |
| estate-phase-3 | 14:44:15Z | SUCCESS | 9 s |  |
| etl-customer-dim-scd2 | 14:44:22Z | SUCCESS | 241 s |  |
| ingest-card-txn | 14:44:35Z | SUCCESS | 123 s |  |
| estate-phase-4 | 14:46:39Z | SUCCESS | 78 s |  |
| etl-customer-txn-summary | 14:48:25Z | SUCCESS | 14 s |  |
| estate-phase-3 | 14:48:26Z | SUCCESS | 14 s |  |
| estate-phase-5 | 14:49:18Z | SUCCESS | 5 s |  |

The stream, its four days caught up after day 4 (findings 21 and 22):

| Job | Started | Outcome | Wall | If it failed or ran wrong, why |
|---|---|---|---|---|
| ingest-customer-events | 16:55:31Z | FAILED | 0 s | no Artio Orchestra context file for the contract (finding 22); then the Kafka extract did not know -add (finding 22) |
| ingest-customer-events | 16:56:32Z | FAILED | 1 s | no Artio Orchestra context file for the contract (finding 22); then the Kafka extract did not know -add (finding 22) |
| ingest-customer-events | 16:57:46Z | SUCCESS | 61 s |  |
| etl-digital-engagement | 16:58:52Z | SUCCESS | 7 s |  |
| ingest-customer-events | 16:59:39Z | SUCCESS | 61 s |  |
| etl-digital-engagement | 17:00:45Z | SUCCESS | 7 s |  |
| ingest-customer-events | 17:01:31Z | SUCCESS | 60 s |  |
| etl-digital-engagement | 17:02:37Z | SUCCESS | 6 s |  |
| ingest-customer-events | 17:03:24Z | SUCCESS | 60 s |  |
| etl-digital-engagement | 17:12:15Z | SUCCESS | 7 s |  |
| estate-phase-5 | 17:12:58Z | SUCCESS | 5 s |  |
