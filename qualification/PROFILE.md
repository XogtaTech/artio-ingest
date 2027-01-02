# The declared deployment profile

A qualification result means nothing without saying what was qualified. This is
the shape of deployment the exercise covers, and everything outside it is
untested rather than unsupported — the difference matters, and is stated here so
nobody has to infer it from a passing report.

## In the profile

**Ingestion, on premises.** `artio-run` orchestrating `artio-extract`,
`artio-ship` and `artio-load` from one host, against a SQL source, writing
Apache Iceberg through a REST catalog into S3-compatible object storage.

**SAP HANA as a source**, through the `hana` connector and the published
connector contract. Step 9 of the exercise runs the connector's live tests
against a real instance: HANA's own types over the wire, NULL distinguished
from the empty string, the conformance suite, and a wrong password that must
not come back carrying the password. It reports NOT RUN without one, and the
rig can start HANA Express behind the `hana` compose profile — on an amd64
host. Apple Silicon cannot run it: HANA's persistence layer calls
`io_setup(2)`, and the x86-64 emulation layer returns ENOSYS.

**Transformation.** `artio-etl` reading and writing the same tables, with a
declared memory budget. Steps 15 to 17 (`transform.sh`) join half a million
orders of the source database to the customers in the lake, set the wrong rows
aside with their reasons, add up revenue, run again in less memory than the join
needs, fail in four ways, and keep a history (SCD2) over three days. Every answer
is compared with one that PostgreSQL or the checker works out without Artio.

**Fan-out.** One destination catalog plus mirrors, through
`destination.catalogs_also`.

**Protection.** Column tokenization. Step 2 applies the local `mask` mode.
Steps 10 to 14 (`vaults.sh`) put card numbers into Artio Custody and encrypt
people under keys of their own in Artio Keyring, and then do to the two what
happens to them in a year: an outage before and in the middle of a load, both
vaults lost and restored from a backup, a person erased, every key changed.

**Incremental ingestion**, driven by the watermark the destination table
carries.

**Kubernetes.** The same image and the same contract, as a Job on a cluster the
exercise does not provision. What the platform requires of that cluster — and
of Vault — is stated in [REQUIREMENTS.md](REQUIREMENTS.md); everything there is
somebody else's to provide, and the exercise reports a missing precondition
rather than building one.

## What the current exercise does not reach

The profile is the deployment shape this platform is meant for. The
qualification exercise covers a subset of it, and the difference has to be
stated or a passing report implies more than it earned.

Not exercised by `qualify.sh` today:

- **The vaults on hosts of their own.** Steps 10 to 14 run both vaults on one
  machine, from their repositories' test environments. The installer, a failover
  between two hosts, and its own way of restoring on new ones are tested with
  the installer (`release/estate/test`, and the notes of each platform release).
- **More of the transformation engine than its everyday shape.** Change streams
  (`artio-etl serve`), deliveries out of the lake and the PySpark engine have
  their own nightly tests against live databases, in artio-etl. They are not
  steps here.

Each is a gap in the *exercise*, not a claim withdrawn from the platform. They
belong on the list of steps that have not run, and the verdict stays INCOMPLETE
while they have not.

## Outside the profile

Named, because a reader will otherwise assume the qualification covers them:

- **The cloud catalogs.** Glue, BigLake and Unity have all been run against,
  and are covered by the capability table rather than by this exercise, which
  runs REST catalogs in containers.
- **The native-driver extractors.** DB2 and ODBC need a vendor C library. They
  are not installed by `docs/install.sh` and are not exercised here.
- **Snowflake and Databricks as readers.** Task #47 remains blocked.
- **Multi-host orchestration.** Artio Orchestra dispatches to agents; this exercise runs
  one host.
- **Scale.** See the thresholds below. Nothing here says anything about a
  workload larger than those.

## The sustained-workload thresholds

Six consecutive incremental days, 2,000 rows each, on top of the ~3,800 the
earlier steps load. The run passes when every day completes, both destinations
finish level, and — the assertion that actually carries the weight — **the
sixth day costs no more than four times the first**.

That last one is the point of a *sustained* workload, and it took a correction
to get right. The first version asserted only a 600-second ceiling on the whole
sequence. Six runs then measured three seconds, which passes a 600-second
threshold by two orders of magnitude: a check with that much headroom cannot
fail, and a check that cannot fail is decoration.

Every day's window is the same 2,000 rows while the destination table grows
under it. So the question a sustained run answers is whether the cost tracks
the window or the table. An incremental pipeline whose sixth day is much slower
than its first has stopped being incremental — it is scanning what it has
already loaded — and that is a real defect a single run cannot show.

The wall-clock ceiling stays, loosely, for a different job: catching a run that
has stopped finishing at all rather than one that got slower. It is deliberately
far above the measured 0.8 seconds per run, because a tighter one would be
measuring the laptop.

Raise the volumes when there is a stated customer workload to match. Until then
a larger number would be a guess wearing a threshold's clothes.

## Why this shape

It is the shape the three-day run exercises, which means the qualification and
the demonstration are testing the same thing rather than two things that
resemble each other. A profile chosen to be easy to pass would qualify nothing.
