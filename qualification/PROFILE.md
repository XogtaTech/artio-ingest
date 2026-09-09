# The declared deployment profile

A qualification result means nothing without saying what was qualified. This is
the shape of deployment the exercise covers, and everything outside it is
untested rather than unsupported — the difference matters, and is stated here so
nobody has to infer it from a passing report.

## In the profile

**Ingestion, on premises.** `snook-run` orchestrating `snook-extract`,
`snook-ship` and `snook-load` from one host, against a SQL source, writing
Apache Iceberg through a REST catalog into S3-compatible object storage.

**Transformation.** `snook-etl` reading and writing the same tables, with a
declared memory budget.

**Fan-out.** One destination catalog plus mirrors, through
`destination.catalogs_also`.

**Protection.** Column tokenization through keyring's envelope encryption, with
the KEK held outside the platform.

**Incremental ingestion and historization**, driven by the watermark the
destination table carries.

## Outside the profile

Named, because a reader will otherwise assume the qualification covers them:

- **Kubernetes and the cloud catalogs.** Glue, BigLake and Unity have all been
  run against, and are covered by the capability table rather than by this
  exercise. The exercise runs one REST catalog in a container.
- **The native-driver extractors.** DB2 and ODBC need a vendor C library. They
  are not installed by `docs/install.sh` and are not exercised here.
- **Snowflake and Databricks as readers.** Task #47 remains blocked.
- **Multi-host orchestration.** Raaga dispatches to agents; this exercise runs
  one host.
- **Scale.** The sustained-workload step below states its own volumes. Nothing
  here says anything about a workload larger than those.

## Why this shape

It is the shape the three-day run exercises, which means the qualification and
the demonstration are testing the same thing rather than two things that
resemble each other. A profile chosen to be easy to pass would qualify nothing.
