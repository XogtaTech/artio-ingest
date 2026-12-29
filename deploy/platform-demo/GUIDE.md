# The Protected Data Plane: A Retail Bank Running Three Business Days On Premises and Across Three Clouds

A retail bank's data platform, built from nothing and run for three
consecutive business days. PCI tokenization and customer-level encryption
happen during ingestion, before a row lands anywhere; the sources stay on
premises and push the protected data up; every ingestion lands in three
clouds at the same time, AWS, Google Cloud and Azure; the ETL runs on a
different cloud each day, and disaster-recovery replicas on the other two
keep up on their own. Every contract was authored in the Artio Ingest UI, every
pipeline in the artio-etl editor, every step driven by Artio Orchestra, and every
number below measured on the run it describes.

This is the platform's third complete run and the only one that is current.
The two before it are in `GUIDE-previous.md` — an eleven-day run grown a day
at a time, and before that a single-machine walk-through. They are archive:
their estate has been torn down and their day numbering is their own. This
document is also what `dist/build.py` renders to the PDF, so there is one
telling of the run rather than a repository copy and a distribution copy that
drift apart, which is what happened to the eleven-day one.

## What you will see

1. **The platform assembled, from nothing** (1 to 6). The estate comes up,
   the contracts are composed in the authoring UI without a line typed by
   hand, the pipelines are drawn in the editor, a Kafka topic joins as a
   fifth source, and Artio Orchestra's graph shows the jobs and what waits on what.
2. **Lean engines: Go, no JVM, no cluster** (4). The extract, the loader
   and the ETL are single static binaries in a 31.6 MB image — the same
   build on the laptop and in all three clouds, starting instantly,
   bounded in memory, with nothing to provision or keep warm between runs.
3. **PCI tokenization and customer-level encryption during ingestion,
   before landing on any cloud** (2, 8 to 10, 13). The card number is
   tokenized through Artio Custody and the person's names, birth date and address
   are encrypted under that customer's own key through Artio Keyring, inside the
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
| bronze | `raw.customer_profile` | artio-run, from Oracle, `load.mode: snapshot` | partition `business_date` |
| bronze | `raw.card_txn` | artio-run, from the mainframe EBCDIC feed, PAN tokenised | partition `business_date` |
| bronze | `raw.branch` | artio-run, from Postgres | partition `business_date` |
| bronze | `raw.customer_event` | artio-run, from a Kafka topic, one bounded window a day | partition `business_date` |
| silver | `silver.customer_dim` | artio-etl SCD2, copy-on-write | `effectiveFrom: business_date`; absent keys closed on the day |
| gold | `gold.customer_txn_summary` | artio-etl | rows carry `business_date`; the day's rows replaced per run |
| gold | `gold.branch_performance` | artio-etl | rows carry `business_date`; the day's rows replaced per run |
| gold | `gold.digital_engagement` | artio-etl | rows carry `business_date`; the day's rows replaced per run |

**Who drives it.** Artio Orchestra. The operator starts a day (the estate's phase 2)
and, from day 2, applies the day's source changes; after that the day is
Artio Orchestra's. A control file releases each ingestion and hands its
`business_date` to the run; the ETL that depends on an ingestion runs once
when it completes, with the same `business_date`, because a dependent run
inherits the parameters of the runs it waited for; and the estate moves
between phases as the work that needs them completes.

## 1. Start from nothing

The easiest way in is one command. On a Mac, on Linux and in a WSL 2 terminal:

    curl -fsSL https://downloads.xogtatech.com/demo.sh | sh

and on Windows, in PowerShell:

    irm https://downloads.xogtatech.com/demo.ps1 | iex

It looks at what the demo needs, asks before it installs what is missing, finds free
ports, and runs the demo in one container (`docker/README.md`). The quickest run
takes about 15 minutes, longer on a slow connection, and was run on a Mac with
Apple silicon, on Windows in WSL 2 and on Linux. The rest of this section runs the
demo on the machine itself.

The demo runs on a Mac, on Linux, and on Windows inside WSL 2. Each needs
Docker with at least 8 GB of memory for its VM or engine and about 35 GB of
disk inside it for the images, the engines' data and the lake (it measured
32 GB through the EHR set), Go 1.26 or later, Python 3.9 or later with
`venv`, Node.js 20 or later, and a few GB on the machine itself for the
tools, the Python environments and the consoles' packages. `setup.sh`
checks each of these, Docker's memory and free disk included, and says
what is missing before it starts anything. SAP HANA, one of the EHR set's sixteen source kinds, runs
only on an x86-64 Linux host; everywhere else the other fifteen run.

**Get the source** (on a new Linux machine do "On Linux" below first: it installs `unzip`). Either the full-source download, every part at the
commit the platform was tested with:

    curl -fLO https://github.com/xogtatech/artio/releases/download/<version>/artio-<version>-full-source.zip
    curl -fL https://github.com/xogtatech/artio/releases/download/<version>/SHA256SUMS | grep full-source.zip | shasum -a 256 -c -
    unzip artio-<version>-full-source.zip

or a clone with its submodules (`git clone --recurse-submodules
https://github.com/xogtatech/artio.git`). Either way the parts sit side by
side, which is the layout the demo expects. GitHub's own **Download ZIP**
leaves every part empty; do not use it.

**On a Mac** (Apple silicon or Intel):

    brew install go python node colima docker docker-compose docker-buildx
    mkdir -p ~/.docker/cli-plugins
    ln -sfn "$(brew --prefix)/opt/docker-buildx/bin/docker-buildx" ~/.docker/cli-plugins/
    colima start --cpu 4 --memory 8 --disk 100

Docker Desktop works as well (Settings > Resources: 8 GB of memory). Two of
the databases, Db2 and Sybase ASE, are published for x86-64 only. Docker Desktop
emulates that on Apple silicon; for Colima it is set up once, with
`docker run --privileged --rm tonistiigi/binfmt --install amd64`. Without it those
two are left out, and nothing else needs it. The demo's folder must be one the VM can read: under your home directory, not
under `/tmp`, which Docker Desktop does not share.

**On Linux** (Ubuntu 24.04 is what it was run on):

    sudo apt update
    sudo apt install docker.io docker-buildx docker-compose-v2 python3-venv unzip curl
    sudo usermod -aG docker "$USER"     # then log in again

Go from go.dev and Node.js 20 or later from nodejs.org unpack into your
home directory and need no root (Ubuntu's own Node.js is 18, which the
consoles' browser tooling refuses). The browser the UI journeys click with
is fetched without root too; on a server with no desktop it also needs its
system libraries. `setup.sh` gives the command for them: run it once, as
yourself, before you onboard a schema (2.6); it asks for your `sudo` password.

**On Windows**, inside WSL 2 (Ubuntu), never from PowerShell or a
`/mnt/c` folder:

    wsl --install -d Ubuntu              # in PowerShell, once; then open Ubuntu

Then, in the Ubuntu terminal, follow the Linux steps above with Docker
Engine installed inside WSL (or Docker Desktop with its WSL integration on
for this distribution), and keep the demo under your WSL home directory
(`~/artio`): a folder under `/mnt/c` is a Windows folder, and Docker, Go
and npm are many times slower there. Give WSL the memory in
`%UserProfile%\.wslconfig`:

    [wsl2]
    memory=12GB

Run `setup.sh` from a WSL terminal: it asks Windows which ports its programs
already use (through Windows interop, which a terminal has), so a port a
Windows program holds is not handed to the demo, and it stops rather than
guess if it cannot ask. The consoles then open in your Windows browser at
`http://localhost:<port>`. Closing the terminal does not stop the demo;
`./estate.sh 0` does. (The run that tested this used Docker Engine inside
WSL and the distribution's default user.)

**Then, on any of the three**, from `artio-ingest/deploy/platform-demo`,
either everything in one unattended run, every choice made on its command
line and nothing asked after it starts:

    ./run-all.sh --accept-db2-licence     # or without it: Db2 is left out; --customers N, --days N, --stop-after
    ./run-all.sh --sources postgres,oracle,mongodb   # only the databases you want onboarded (all, or none)
    ./run-all.sh --sources postgres --sets bank --days 1 --customers 10000   # the quickest run: one database, the bank set, one day

which runs the steps below and this section's business days, the EHR and
bank sets, Artio DR and the evidence. It says what each step does, shows a line
every half minute, and prints a summary of every step. Then it shows one customer and one
card payment of day 1: as the bank has them, as they are in the lake, and what can
be read of the customer after their key was destroyed:

                      at the bank         in the lake
        FIRST_NAME    Priya               enc:dek-DSdVTwEGeMU5:YOISGKQ2x...
        SSN           111660179           600340381
        PHONE_MOBILE  2809127094          ••••••7094
        CARD_NUMBER   4111110000009014    a4e96cb76ef1694e

      Customer 97's first name, opened with their key:  Priya
      The same after the customer was erased:           refused (410)

The consoles stay up. In Artio Orchestra's, enter `retail-banking` under Project and
press Apply: the demo's jobs and runs are in that project. The step before the last
fails the demo when Artio Orchestra counts any of those runs as failed.

Or the same steps by hand:

    ./setup.sh                 # once: the ports, the tools into ~/.artio/bin, the Python environments, the consoles' packages
    ./estate.sh purge          # every container, volume and the demo's state
    ./estate.sh 1              # the constant plane: Artio Orchestra, the lake, metrics, lineage, authoring
    ../../../artio-orchestra/.venv/bin/python artio-orchestra/register.py

`setup.sh` builds the tools from the source; with a release installed
instead (`release/install.sh`), run it with `ARTIO_SKIP_TOOLS=1` and
`register.py` finds the tools on `PATH`.

**Ports.** The first thing `setup.sh` does is choose the demo's host
ports: about forty, every one it publishes or listens on, each listed once
in `ports.sh`. A port something on this machine already uses is moved to
the next free one (on Windows that includes the ports Windows programs
hold, which a browser would otherwise reach instead), and it says which
moved:

    ports: moved because something on this machine already uses them:
      lake object store (S3): 9000 is taken, using 9002 (ARTIO_LAKE_PORT)
      authoring API: 8081 is taken, using 8082 (ARTIO_INGEST_API_PORT)

The choices are kept in `.state/ports.env`, and everything after reads
them from there: `estate.sh`, `env.sh`, `day.sh`, the compose files, the
contracts, the jobs Artio Orchestra runs and the consoles. A purge keeps
them. To choose a port yourself, set its variable before `setup.sh`
(`ARTIO_LAKE_PORT=9100 ./setup.sh`); what you set wins and is kept. If
another program later takes a recorded port, `estate.sh` stops and names
it; `./estate.sh 0 && ./setup.sh --reassign-ports` moves the demo off it,
and the next `estate.sh` makes the affected containers again on the new
port.

Then a business day, on this machine alone:

    ./day.sh 1                 # day 1 (2026-09-01) for 100,000 customers; the run below used 10,000,000
    ./keys/keys.sh             # key management (run-all.sh runs it here): see below
    ./day.sh 2                 # day 2: 1% of the profiles change
    ./day.sh 3                 # day 3, and so on: the same graph every business day

`keys/keys.sh` is the estate's key management, on the data day 1 loaded.
Artio Custody's key that seals card numbers is rotated: every card in the
vault is re-encrypted under the new key while the estate runs, each one is
checked to detokenise unchanged, and the old key is retired. Customer 97 asks
to be erased under GDPR Article 17: Artio Keyring destroys their key, so their
enciphered names, birth date and address, in every copy of every table, can
no longer be read (the same ciphertext that opened a moment before is refused
with 410, while customer 98's still opens), and the attestation lands in
`evidence/keyring/erasure/`. The bank removes them from its core system too,
so day 2 loads one customer fewer. Then Keyring's KEK, which wraps every
customer's key, is rotated on an approval record (in a deployment, the merged
pull request with two reviewers the vault requires; here a stand-in named as
one, in `evidence/keyring/rotation/`), and the old KEK is retired. Customer
98 still reads, and customer 97 stays erased. `ehr/.venv/bin/python look.py show` then
shows customer 97 and one card before and after, as `run-all.sh` does at its end.

The customer count is the one size setting, 100,000 unless you give day 1
another (`./day.sh 1 1000000`) or set `ARTIO_DEMO_CUSTOMERS`. Later days
keep day 1's count. A larger bank needs more Docker memory: 10,000,000
customers needs at least 10 GB. `RUNBOOK.md`, "Larger runs", has the
measured needs at each size.

`day.sh` brings the sources to the day (the customer profile in the bank's
core database, which is Oracle, or Postgres when `run-all.sh --sources`
leaves Oracle out; the branch
table, the day's Kafka window, the mainframe feed and its control file),
starts the day with `estate-phase-2` and lands the profile's control file;
from there it is Artio Orchestra's, and the script prints each job as it
runs until `estate-phase-5` succeeds. The other control files land as their
sources come up, the way a sender's would: the card feed's once
`estate-phase-3` has started Artio Custody, the branch table's and the
stream's once `estate-phase-4` has started them. No contract or pipeline says
where the lake is. Each names `bank-lake`, and a catalogs file says what
`bank-lake` is: `catalogs/local.json` this machine's lake, `catalogs/clouds.json`
Glue with BigLake and Unity Catalog committed in the same load. artio-run,
artio-etl and the authoring API read the same file, chosen by `ARTIO_TARGET`
(`local` by default) or named outright with `ARTIO_CATALOGS_FILE`, so the
contracts that ran in three clouds are the ones that run here, unchanged,
and nothing here needs a cloud account. The sources are produced in the
shape today's contracts read, after the schema changes sections 9 and 10
walk through.

What changes between the two files is what the lake may receive.
`catalogs/local.json` says `"egress": "permitted"`: the lake is on this
machine, so a column classified and carried in the clear may land in it.
That entry speaks for `bank-lake` only: a cloud catalog added beside it
(`also`) is held to its own entry, or to `protected`.
`catalogs/clouds.json` says nothing, and a lake that is not a local path is
held to `protected`: every classified column leaves protected, and a contract
that would carry one in the clear is refused before a row is read
(`artio-run/README.md`, "Destination egress policy"). The four bank
contracts protect every column they classify, so they run in both.

### The EHR set: breadth, as many tables as you want to test

Beside the bank's four sources, `ehr/ehr.sh` runs an ambulatory EMR: 18
tables (patient, encounter, claim, prescription, lab results and the rest)
in each of 16 source kinds, 288 pipelines in all, each one an Artio
Orchestra job into `bank-lake`. Pick the kinds you would use:

    ./ehr/ehr.sh --list                 # the kinds, and the engine each needs
    ./ehr/ehr.sh postgres oracle csv    # 54 pipelines
    ./ehr/ehr.sh all                    # all 288

| Kind | Source | Engine started for it |
|---|---|---|
| csv, jsonl, parquet, avro | files | none |
| fixed, ebcdic | mainframe-style records and copybooks (ASCII, cp037) | none |
| sqlite | a database file | none |
| postgres, mysql, mariadb | open-source databases | the branch Postgres, MySQL 8.4, MariaDB 11.4 |
| oracle, sqlserver | enterprise databases | Oracle Free, Azure SQL Edge (SQL Server's wire protocol, native on Apple silicon) |
| db2 | IBM Db2 | Db2 Community (amd64 only: emulated on Apple silicon, several minutes to start the first time) |
| sybase | SAP ASE 16 | `datagrip/sybase:16.0` (amd64 only; a database each for the EHR and bank sets) |
| hana | SAP HANA, read through its connector (artio-hana) | HANA, express edition (amd64 only, about 8 GB of memory, several minutes to start; SAP's developer licence) |
| mongodb | MongoDB, read through an out-of-process connector (`~/.artio/connectors/artio-connector-mongodb`) | `mongo:8.0` (native on Apple silicon; a database each for the EHR and bank sets) |

`ehr.sh` starts each engine when its kinds come up, loads the 18 tables,
runs their pipelines four at a time (`EHR_PARALLEL`) and stops it again, so
the set fits beside the rest of the demo; 2,000 rows a table unless
`EHR_ROWS` says otherwise. Every pipeline protects what its contract says:
format-preserving encryption on the identifiers, two card columns a kind
tokenised by Artio Custody. The contracts are the ones authored through the
Artio Ingest UI in the scale run (`deploy/scale/artifacts/contracts/`), made
this demo's by `ehr/ehr.py`: `bank-lake`, this checkout's files and engines.
Db2 needs IBM's driver in artio-extract; `ARTIO_WITH_DB2=1 ./setup.sh`
fetches it into `~/.artio/db2` (its licence is IBM's) and builds against it.
HANA is read through a connector (artio-hana, in artio-extract) rather than a driver:
its contracts name `kind: hana` with the host and user as options and the
password by reference (generated once into `.state/hana.env`). A connector
reads its table whole, so a HANA pipeline has no watermark and every run
merges a full read on the keys. HANA wants about 8 GB to itself: a Linux box
with 12 GB runs it with the other engines stopped, as `ehr.sh` arranges.
SAP ships HANA express for x86_64 Linux only, and on Apple silicon it does
not come up: under QEMU it has no asynchronous I/O, and under Rosetta the
system database starts but the tenant never does. On a Mac, run every other
kind and HANA on a Linux box; `estate.sh` says so rather than trying.
Db2 and Sybase, amd64 only too, run on a Mac under either, faster under
Rosetta (`colima start --vm-type vz --vz-rosetta`, with Rosetta 2 installed).
MongoDB is read through a connector too, but one that is a program of its
own: `setup.sh` builds `artio-connector-mongodb` into `~/.artio/connectors`,
where artio-extract finds it (`ARTIO_CONNECTORS_DIR` names another place);
it is not compiled into artio-extract. Its contracts name `kind: mongodb`,
the table as `<database>.<collection>` (`emr.mgo_patient`), the URI
(`mongodb://127.0.0.1:55548/?authSource=admin`, never with a password in it)
and user as options and the password by reference, generated once
into `.state/mongodb.env`. Each table is a collection whose documents carry
the row's key as `_id`; every field reads as text. Like HANA it has no
watermark: every run reads the collection whole and merges it on the keys.
Unlike HANA it runs natively on Apple silicon, in well under a GB.
At the end the script prints, for every kind, how many pipelines ran,
passed and failed, and the log of any that failed.

`ehr.sh` runs the contracts the scale run authored. To see the database
kinds onboarded from nothing instead, through the Onboard schema page,
registered in Artio Orchestra and run by it, use `ehr/onboard.sh` (2.6).

![Artio Orchestra after registration: eleven jobs, no runs](evidence/artio-orchestra/overview-day1.png)

## 2. The contracts, authored in the Artio Ingest UI

Nothing here was written by hand into a contract. A reviewer walks the
authoring UI for each source; the contract at the end is composed by the
page, validated by `artio-run validate` inside it, and written to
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
| FIRST_NAME, MIDDLE_NAME, LAST_NAME, DOB, ADDR_LINE1 | pii | **encrypt**, under the customer's own key (subject `customer`, keyed by CUSTOMER_ID) | Artio Keyring: one key per person, so one person can be erased |
| SSN, ID_DOC_NUMBER | pii | **format-preserving encryption**, column tweak | Artio Ingest, FF1 under the dataset key: still looks like an SSN, joins and validates as one |
| EMAIL | pii | **pseudonymize**, dataset scope | Artio Ingest: the same address gives the same pseudonym across the dataset, so joins survive |
| PHONE_MOBILE, PHONE_HOME, PHONE_WORK | pii | **mask**, last 4 kept | Artio Ingest |
| POSTAL_CD | pii | **mask**, last 3 kept | Artio Ingest |
| CITY | not classified | carried as it is: on its own, a city is not personal data | |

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
and a copybook; artio-decode reads a bounded sample from the file to
propose the schema; the classifier finds the PAN, and the decision is
**vault-token**: the PAN leaves the extract as a token issued by Artio Custody,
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

**2.6 A whole schema at once: Onboard schema.** The walk above is one table
at a time, which is right for the four sources a bank cares most about and
too slow for the rest. *Onboard schema* takes a connection and a schema and
proposes a pipeline for every table in it, at once:

- **keys** from the database's own catalog (primary key, unique constraints,
  identity columns), never guessed from the data;
- **the column that says a row changed**: a rowversion, then a timestamp
  named like a change time, then an ISO timestamp kept as text, which the
  page recognises from the sample;
- **how to load it**: keys and a change column make a merge that reads only
  what changed since the last run, a change column alone an append, neither
  a daily snapshot;
- **each column's classification and protection**, from the classifier, the
  way the single-table walk proposes it.

What is left to a person is what only the data's owner knows. They confirm
each table's classification (a column the classifier missed is classified,
and one it flagged that is not sensitive is cleared), check the key, and
choose or confirm the change column. The page refuses to confirm what would
not run: a merge with no key, an incremental load with no change column, a
protected column as the merge key or the change column, a card column
format-preserved without the acknowledgement that it is then not
PCI-descoped. A table with nothing left to resolve is confirmed with the
rest in one click.

*Generate* composes and validates every confirmed table's contract, as the
single-table page does. *Register in Orchestra* makes each one an Artio
Orchestra job, with its run context, on the `ingest-lane` resource that
`register.py` creates, whose capacity (`ARTIO_ORCHESTRA_INGEST_LANE`, 4) is
how many run at once. *Run N now* runs them. A job with a change column
runs incrementally: the first run, with nothing loaded yet, is the full
load, and every later one reads only the rows past the watermark the
destination records. One job is both the initial load and the daily delta.

`ehr/onboard.sh` runs this for the EHR set's databases on this one machine,
the way a person would at the page (`ui/onboard-journey.mjs` drives a real
browser and photographs each step). For each kind it:

1. starts the engine and loads the 18 tables;
2. adds the database as a connection by reference;
3. onboards the schema: propose, review, confirm, generate, register, run;
4. changes 100 rows in each of the 7 tables that have a change column;
5. runs again;
6. checks the result.

The check expects 2,000 rows read per table on the first run. On the
second, the 7 incremental tables read exactly the 100 changed rows each and
the 11 snapshots read 2,000 again, and the lake holds 2,000 rows in every
table. The only input is what the owner would decide: per table, the
change column and the sensitive columns' classes (`ehr.py spec` writes it
down). Everything else is the page's own proposal, left as it is.

    ./ehr/onboard.sh sqlite postgres      # or: all (sqlite postgres mysql mariadb oracle sqlserver db2 sybase hana mongodb)

HANA's and MongoDB's second runs are not incremental: read through
connectors, they have no watermark, so the check expects 2,000 rows read again in every table (merged
on the keys where a table has a change column, the day's snapshot where it
has none), and still 2,000 in the lake.

Screenshots and each run's results land in `evidence/onboard/<kind>/`.

`bank/onboard.sh` does the same for a bank: a retail bank's debit business in
16 tables (`deploy/scale/bank_schema.py`): customers, accounts, debit cards
and every card transaction, ATM withdrawals, direct debits and their
mandates, payees, disputes, fraud alerts, fees, statements and products.
Card numbers go to Artio Custody for a token; account, identity and contact
numbers are enciphered with format-preserving encryption; names are
classified and carried in the clear. 12 tables have a change column and run
incrementally; the 4 without one (ATMs, fees, statements, products) are
daily snapshots. The tables sit beside the EHR set's in the same engines,
under prefixes of their own, and land in the lake's `bank` namespace.

    ./bank/onboard.sh postgres oracle     # or: all

Its evidence lands in `evidence/onboard-bank/<kind>/`.

Db2 is the slow one on a Mac, and only there: IBM publishes its image for
amd64 alone, so on Apple silicon every statement is emulated. Loading its 18
tables takes 10 to 15 minutes and proposing a few more, and much longer while
anything else is busy (a Spotlight reindex tripled both). That is the
emulator, not the ingestion: on x86 the same container read 10,000,000 rows
in 67 s while minting tokens and 5 s resolving them
(`estate-lab/solo/SESSION-PLAN-9BOX.md`).

![Postgres: 18 tables proposed, keys from the catalog, the change column found](evidence/onboard/postgres/first/02-proposed.png)

![Postgres after the change: the incremental tables read 100 rows, the snapshots 2,000](evidence/onboard/postgres/second/01-runs.png)

## 3. The pipelines, authored in the artio-etl editor

The silver and gold pipelines were built in artio-etl's editor — the
canvas, the inspector, Save — against a control plane that keeps the
pipelines in `etl/` and lets artio-etl judge every save. The walk is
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

Three binaries do the work. `artio-extract` reads a source and protects
the data as it streams; `artio-load` commits the protected shards into
each catalog; `artio-etl` runs the pipelines. They are Go, statically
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
Oracle, tokenizes the card number through Artio Custody and encrypts each
person's fields under their own key through Artio Keyring *inside the stream*,
and writes the day's Parquet shards in about seven minutes on a laptop.

**What each kind of work actually costs.** Measured on this run, by
sampling the process's own resident memory on this machine and the
container's working set in the pod. Ingestion runs on premises beside the
sources on a 12-core laptop, where nothing constrains it; the ETL runs in
one pod with 6 GiB requested, a 6.8 GiB limit, and a hard ceiling of two
cores. What each side was allocated and how much of it was kept busy is
on the run-in-numbers page near the front; here is where the time and the
memory went.

*Ingestion — four sources, four shapes:*

*Ingestion — four sources, four shapes:*

| Source | Shape | Rows | Wall | Peak memory | CPU |
|---|---|---|---|---|---|
| Oracle KYC profile | relational, tokenized and encrypted in the stream | 9,999,999 | 11 m 39 s | 597 MiB | 214 s |
| Mainframe card feed | EBCDIC, fixed-width copybook, PAN tokenized | 2,000,000 | 2 m 49 s | 1,114 MiB | 58 s |
| Kafka customer events | streaming, one bounded daily window | 1,000,000 | 1 m 24 s | 241 MiB | 12 s |
| Postgres branch master | relational, manager names encrypted | 60 | 19 s | 99 MiB | under a second |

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

*ETL — the day's four pipelines, all in one pod:*

| Pipeline | Rows out | Wall | Peak working set | CPU |
|---|---|---|---|---|
| `silver.customer_dim`, SCD2 over 10 M rows | 10 M compared | 1 m 54 s | 4,480 MiB | 148 s |
| `gold.customer_txn_summary` | 1,546,292 | 33 s | 5,772 MiB | 45 s |
| `gold.digital_engagement` | 17 | 18 s | 2,703 MiB | 21 s |
| `gold.branch_performance` | 60 | 14 s | 1,784 MiB | 13 s |

Two things in that pair of tables are worth pausing on.

**Ingestion is nearly free, and it streams.** Ten million customer rows
are read from Oracle, the card number tokenized through Artio Custody, the
names, birth date and address encrypted under each customer's own key
through Artio Keyring, encoded to Parquet and committed into three clouds — in
**597 MiB** of memory. Nothing is buffered; protection happens row by row
inside the stream. The EBCDIC feed is the memory-heaviest of the four at
1.1 GiB because a fixed-width record has to be decoded and re-laid out,
and it is still an order of magnitude below what the ETL needs.

**Ingestion's wall time is the network, not the work.** The extract spends
it waiting for bytes to leave rather than computing, which is also why its
memory figure is so small: a stream that is never ahead of the network has
nothing to hold. A faster link shortens these runs without needing another
core.

One note for anyone sizing the pod: it is capped at two cores by its
cgroup, but `nproc` inside reports the node's four, so the Go runtime
sizes its scheduler for four and the kernel throttles it to two. Setting
GOMAXPROCS to the allocation would remove the mismatch; at this
concurrency it costs nothing measurable, and at a tighter ratio it would.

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

**The contract, authored in the Artio Ingest UI.** A stream is connection-shaped:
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
| customer_id | not classified | carried as it is: an internal surrogate key, and the join key to the dimension |

![The stream's decisions](evidence/ui/customer-events/05-decisions.png)
![The contract: a topic, a snapshot partitioned by the business day](evidence/ui/customer-events/08-contract.png)

**The gold table, in the artio-etl editor.** The day's window of the
stream joined to the dimension's current rows for the customer's segment,
then three passthroughs — engagement, failures, payments — grouped by
day, segment and channel, and an overwrite that owns only the day's rows:
`gold.digital_engagement`.

![Digital engagement: the stream block](evidence/ui/etl/digital_engagement/02-block-df_events.png)
![Digital engagement: the target load](evidence/ui/etl/digital_engagement/10-target-gold-digital_engagement.png)

**Artio Orchestra.** Two more jobs: `ingest-customer-events`, released by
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
IP address is masked to its last three digits, and the customer id, an
internal surrogate key, is carried as it is for the join.

The gold table, one day per run (`probe_digital_days`): a million events
a day over fifteen segment-and-channel rows, the failures and the
payments counted:

| business_date | segment_channel_rows | events | failed_events | payments | payment_cents |
|---|---|---|---|---|---|
| 2026-09-01 | 15 | 1000000 | 299457 | 99731 | 12471890065 |
| 2026-09-02 | 15 | 1000000 | 299352 | 100112 | 12595044052 |
| 2026-09-03 | 15 | 1000000 | 299851 | 100186 | 12583946334 |

## 6. Artio Orchestra's graph

Eleven jobs and their schedules:

| Job | Released by | Waits for | Then |
|---|---|---|---|
| estate-phase-2 | the operator | | Oracle and Artio Keyring up |
| oracle-day-changes | the operator, `business_date=…` | | a day's changes in Oracle |
| ingest-customer-profile | `customer_profile_*.ctl` | estate-phase-2 | `raw.customer_profile`, one partition |
| etl-customer-dim-scd2 | its dependency completing | ingest-customer-profile | `silver.customer_dim` |
| estate-phase-3 | its dependency completing | etl-customer-dim-scd2 | Artio Custody up, Oracle and Artio Keyring stopped |
| ingest-card-txn | `card_txn_*.ctl` | estate-phase-3 | `raw.card_txn`, one partition |
| estate-phase-4 | its dependency completing | ingest-card-txn | branch Postgres up, Artio Custody stopped |
| ingest-branch | `branch_*.ctl` | estate-phase-4 | `raw.branch`, one partition |
| etl-customer-txn-summary | its dependencies completing | ingest-card-txn, etl-customer-dim-scd2 | `gold.customer_txn_summary` |
| etl-branch-performance | its dependencies completing | ingest-branch, ingest-card-txn | `gold.branch_performance` |
| estate-phase-5 | its dependencies completing | both gold jobs | only the constant plane left up |

Two things in Artio Orchestra make "its dependency completing" mean what it says.
A job that only waits for others has no clock: its slot is the moment the
latest of its dependencies last finished, the ledger's claim on that slot
makes it one run, and the upstream finishing again tomorrow makes a new
slot. And a dependent run inherits the parameters of the runs it waited
for: the Agent reports every `ARTIO_ORCHESTRA_PARAM_*` a run had in its outcome, the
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

![The jobs page, with the stream](evidence/artio-orchestra/jobs-graph-stream.png)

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
artio-load: pushed 1 file(s) to s3://artio-demo-…/landed/branch
artio-load: replaced partition business_date=2026-09-03 of raw.branch      # Glue
artio-load: classification unchanged for 3 column(s)
artio-load: Glue column parameters set on 3 column(s)
artio-load: replaced partition business_date=2026-09-03 of raw.branch      # BigLake
artio-load: classification unchanged for 3 column(s)
artio-load: -object-prefix @table resolved to abfss://…/__unitystorage/…
artio-load: pushed 1 file(s) to abfss://…
artio-load: replaced partition business_date=2026-09-03 of raw.branch in two commits (this catalog takes one snapshot per update)
artio-load: classification unchanged for 3 column(s)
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
printed. A contract carries a reference — `vault:secret/data/artio/branch#dsn`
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
| estate-phase-2 | this machine | 12 s | Artio Orchestra, the lake, Oracle and Artio Keyring up |
| ingest-customer-profile | this machine → 3 clouds | 13 m 31 s | 10,000,000 rows → partition 2026-09-01 |
| etl-customer-dim-scd2 | EKS | 2 m 21 s | 10,000,000 rows into a new `silver.customer_dim` |
| estate-phase-3 | this machine | 20 s | Artio Custody up; Oracle and Artio Keyring stopped |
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
compute runs: the same artio-etl in a pod reads and writes the same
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

## 13. Artio Custody and Artio Keyring: what protected the data, on the record

Two services do the protection the contracts asked for, and both leave
evidence a reader can check.

**Artio Custody, for the PAN.** Every card row's PAN went out of the extract as
a 16-hex-character token from Artio Custody's vault, over the batch door, 10,000
values a request. The token is the same for the same PAN every day, so
the feed still joins on it; the PAN itself is in the vault and nowhere
else.

After day 1 the vault held 1,171,542 PANs, the distinct cards behind the
day's 2,000,000 transactions, each represented in `raw.card_txn` by a
token. Who may turn a token back into a PAN is a matter of principal and
capability at Artio Custody's gateway, and three test principals show it. One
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

**Artio Keyring, for the person.** Every profile row's names, birth date and
address are encrypted under the customer's own key; Artio Keyring holds one
subject per customer and a sighting for every dataset the customer's
data landed in. That is what makes an erasure possible: destroy one
person's key and their data, wherever it was copied, is ciphertext with
no key — the copy need not be found.

After day 1's profile snapshot Artio Keyring held 10,000,000 subjects and
10,000,000 sightings; after the branch master, sixty more, the branches
whose managers' names are encrypted under the branch's key. Every one of
the three days added its sightings, in every cloud the day landed in.

**An erasure.** On day 3 a deletion request arrived for customer 97, and
the custodian acted on it with the operator's own tool, which writes its
attestation before it reports success:

```
$ artio-keyring status -subject customer:97
customer:97: live — operational key available
  seen in customer-profile-kyc

$ artio-keyring erase -subject customer:97 -reason "deletion request DR-2026-0903-097" -requested 2026-09-03
customer:97: erased
  across customer-profile-kyc
  1 key(s) destroyed: dek-8UuTS6Nd2hfh
  actioned in 4 of 30 days — within the statutory window
  evidence: evidence/keyring/erasure/erase-customer_97-20260907T233955.265Z.json

$ artio-keyring status -subject customer:97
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
Artio Keyring refused to encrypt for an erased subject and the ingestion stopped
at the first such column, three seconds in, before a row was written:

```
extract: tokenize: column FIRST_NAME: keyring: subject customer:97 was erased at 2026-09-07T23:39:55Z
```

The system of record then deleted the customer, the day was run again and
landed 9,999,999 rows, and the dimension closed customer 97's version by
absence. An erasure that the next feed could undo would be no erasure.

## 14. Lineage and metrics

Every artio-run ingestion emits OpenLineage to Marquez, and the run's
nominal window is its business day, so Marquez lists a feed read after
midnight under the day it was for.

![Marquez: raw.customer_profile](evidence/lineage/marquez-lineage-raw.customer_profile.png)

![Marquez: raw.card_txn](evidence/lineage/marquez-lineage-raw.card_txn.png)

artio-run pushes its metrics to the Pushgateway at the end of every run
and artio-etl at the end of every pipeline; Grafana has a dashboard for
each.

![Grafana: artio platform](evidence/observability/grafana-artio-platform.png)

![Grafana: artio-etl pipelines](evidence/observability/grafana-artio-etl-pipelines.png)

![Tempo: a artio-run trace](evidence/observability/tempo-trace-artio-run.png)

## 15. The estate, and what it cost

The estate moves between its phases every day, every transition but the
first of each day released by the work that needed it completing. Phase 2
(Oracle and Artio Keyring) for the profile snapshot, phase 3 (Artio Custody) for the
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

![The jobs page, with the stream](evidence/artio-orchestra/jobs-graph-stream.png)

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

## 16. Reverse pipelines: the lake read back, on site

Everything above protects data on its way out. A reverse pipeline is the way
back: it reads a protected lake table, asks the vaults to reveal the columns it
names, and delivers the clear values to a destination on site. The design is
ADR 0004 in artio-ingest. The contracts are in `reverse/`, and the grants that
admit them are in `reverse/grants.json`.

| Job | Contract | Identity profile | Delivers |
|---|---|---|---|
| `reverse-chargeback-pg` | `chargeback-pg` | `reveal-chargeback` | the day's returns, card numbers revealed by Custody, into `settlement.chargebacks` in the settlement Postgres |
| `reverse-kyc-file` | `kyc-review-file` | `reveal-kyc-review` | one branch's customers, names opened by Keyring, as a CSV under `.state/delivered/review` |
| `reverse-settlement-sealed` | `settlement-sealed` | `reveal-settlement` | every card transaction of the day to the acquirer, card numbers sealed to the acquirer's key |
| `reverse-settlement-unsealed` | `settlement-unsealed` | `reveal-settlement` | refused: card numbers in bulk do not leave one batch at a time |
| `reverse-chargeback-nogrant` | `chargeback-pg` | `reveal-chargeback` | refused: no grant names this job |
| `reverse-chargeback-marketing` | `chargeback-pg` | `reveal-marketing` | refused: its token is pinned to the purpose marketing |

Artio Orchestra mints each run a workload token: `sub` is
`retail-banking/<job>`, and `artio_purpose` is the profile's purpose
(`artio-orchestra/identity-profiles.json`). The agent hands the token to the job
as `ARTIO_REVEAL_TOKEN_FILE`. The vaults trust Orchestra's issuer through the
JWKS that `artio-orchestra/up.sh` publishes, and `estate.sh` renders the grants
into each vault's reveal policy whenever Custody or Keyring comes up.

After a day has run:

```bash
mkdir -p .state/reverse
"${ARTIO_BIN:-$HOME/.artio/bin}/envtool" -keygen -pub .state/reverse/acquirer.pub -priv .state/reverse/acquirer.key
                                    # the acquirer's key pair; in production the acquirer sends the public half
./estate.sh 6                       # Custody, Keyring and the settlement Postgres up; the grant now names that key
(. ./env.sh && ARTIO_VAULT_URI=$ARTIO_REVEAL_CUSTODY_URI "${ARTIO_BIN:-$HOME/.artio/bin}/artio-run" validate reverse/chargeback-cloud.yaml)
                                    # refused, as it should be: clear card numbers would leave the premises
```

Start any job with Run now in the console (enter `retail-banking` under Project
and press Apply), or with `POST /projects/retail-banking/jobs/<job>/runs`. Each
run's `run.json` is in `.state/runs/<contract>/runs/<time>/`. They have no clock, as
they need what phase 6 has up. While it is up, the first two can run every ten minutes:

```bash
ARTIO_REVERSE_CRON='*/10 * * * *' ../../../artio-orchestra/.venv/bin/python artio-orchestra/register.py
```

`register.py` without the variable takes them off it again. Do that before you leave phase 6.

Before any row is read, `artio-run` checks the destination's egress in reverse.
It then asks each column's vault whether a grant covers the run's identity,
purpose, column and class. The delivery stages and commits:

- the database delivery is one transaction;
- the file is written beside its final name and renamed into place;
- the sealed file is committed only after the data has committed.

A refusal or failure leaves the destination as it was.

`reverse-settlement-sealed` is delivered: Custody seals an export only to a key that
the grant names, and `reverse/policies.py` puts the fingerprint of `acquirer.pub`
into it when phase 6 comes up. The three that the table above calls refused end as
`FAILED` in the console, which is the point of them.

What this machine showed (100,000 customers, day 1; the row counts differ with the days
loaded). The rows on approvers were taken before and after the two in `grants.json` were added:

| What | Result |
|---|---|
| `reverse-chargeback-pg` | 2,504 rows in `settlement.chargebacks`; 2,309 distinct card numbers revealed in 6 requests, every one a valid card number |
| `reverse-kyc-file` | 1,622 rows; 3,244 names opened by Keyring, none left as `enc:` |
| `chargeback-cloud` at validate | `refused: egress in reverse: ... "s3://partner-drop/chargebacks" is not a local directory ... "card_number" (pci, revealed from vault-token)` |
| `reverse-chargeback-nogrant` | `artio-custody refused (HTTP 403, reason no-grant)`, before any row |
| `reverse-chargeback-marketing` | `artio-custody refused (HTTP 403, reason purpose): the identity token is bound to another purpose` |
| `reverse-settlement-unsealed` | 8,192 card numbers revealed, then `REVEAL_REFUSED ... reason bulk` at Custody's 10,000 per run; no file |
| `reverse-settlement-sealed`, grant without approvers | `reason approval: export requires two approvers on the grant above 10000 rows`; no file, no partial |
| the same with its two approvers, as `grants.json` has it now | 20,000 rows delivered with the token; 11,455 card numbers sealed to the acquirer; `envtool -open` with the acquirer's key opens all 11,455, and every row's token is in the sealed map; any other key is refused |
| `tok-gateway` stopped after the first allowed batch of a chargeback run | `REVEAL_FAILED ... the vault could not be reached`; `settlement.chargebacks` keeps the same 2,504 rows and digest |
| a delivered customer erased (`ARTIO_DEMO_ERASE=<id> ./keys/keys.sh`), then `reverse-kyc-file` | `REVEAL_REFUSED ... HTTP 410, reason erased`; the earlier file is unchanged, and there is no partial |

Every request id in `run.json`'s `audit_join` matches a `reveal` line in the
gateway's or Keyring's log, with the same principal and token `run_id`. The
reveal lines carry the engine's run id as `query_id`, and Custody's are joined
to vaultsvc's `vault access` lines by the same id. The refused requests are
there too. A scan of every vault and Orchestra log and every run directory
found none of the 11,491 values delivered.
