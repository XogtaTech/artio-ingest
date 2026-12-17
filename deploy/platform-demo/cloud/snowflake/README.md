# Snowflake on each cloud, over that cloud's own catalog

> **Status: not yet run.** No results from this plan exist. Snowflake itself has
> read tables Artio wrote: the August 2026 cloud tests
> (`docs/history/2026-08-cloud-test-plan.md`).

Three Snowflake accounts, one in each cloud, each pointed at the catalog its
own cloud already holds: Glue on AWS, BigLake on GCP, Unity on Azure. No
federation and no cross-cloud reads. The question is narrow and worth asking
on its own: **does the same SQL against the same tables behave the same way
when the catalog underneath changes?**

If it does, the estate is cloud agnostic twice over. The data plane was
already proven by the runs themselves, ingestion and ETL moving between
clouds without a pipeline changing. This adds the consumption layer, and the
claim becomes one lakehouse with three interchangeable floors.

Nothing here writes. The Iceberg tables are unmanaged in every account: the
catalog stays the record, the loader on the laptop stays the only writer, and
Snowflake is a reader that can be deleted and recreated at will.

## Order

1. Finish the three-day run, so all three clouds hold the same three days.
2. `aws.sql`, `gcp.sql`, `azure.sql` in their own accounts. Each is a paste
   from top to bottom, pausing at the `DESCRIBE` statements that print values
   the cloud needs back.
3. `probe.sql`, unchanged, in all three. Keep the three outputs side by side.

## What differs before you start

The three setups are not the same length, and where they differ is itself the
finding.

| | AWS Glue | GCP BigLake | Azure Unity |
|---|---|---|---|
| Authentication | SigV4, an IAM role | workload identity federation | OAuth client credentials |
| Round trips to the cloud console | two | two | none |
| External volume | needed | needed | not needed |
| Credential for the files | Snowflake's own | Snowflake's own | vended by the catalog |
| Snowflake's own identity | an IAM user it prints | a subject it prints | none |

Unity is the shortest because it vends storage credentials with the table, so
Snowflake never needs its own way to the container. Glue and BigLake both
hand back a table and leave the reader to reach the files, which is why each
needs an external volume and a second grant.

## The Databricks OAuth secret

Azure needs one credential the estate does not already have. The loader
authenticates to Unity's Iceberg REST endpoint with an Entra token; Snowflake
authenticates to Unity's own token endpoint (`/oidc/v1/token`) with a
Databricks-issued OAuth secret for the same service principal. Neither
endpoint accepts the other's credential, so `artio-demo-runner` ends up
holding two secrets for one identity. `azure.sql` says where to generate it.

## Reading the results

The probe file asks twelve questions in a fixed order. The first seven should
give identical answers in all three accounts; if they do not, the difference
is in the catalog's type mapping or its statistics, not in the data. Questions
eight and nine are about history, which each catalog exposes differently.
Question ten is the day-2 schema change, which is the one place a catalog can
disagree about what the table even is. Question twelve is the set of things
that must fail.
