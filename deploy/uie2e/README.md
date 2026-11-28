# UI end-to-end test

Drives a real browser through contract authoring against live infrastructure:

    postgres (docker) -> artio-ingest-api :8081 -> artio-ingest-ui :5173
      -> contract written to disk -> artio-run -> Iceberg REST catalog on MinIO

## Prerequisites

- The `artiobench` stack running (MinIO :9000, Iceberg REST catalog :8182) —
  see docs/local-catalog-stack.md
- This directory's docker-compose.yml: `source-pg`, Postgres 17 on :5433,
  database `sourcedb`, user `artio`. It creates no table: the script expects
  the source table (`E2E_SOURCE_TABLE`, default `public.customers`) to exist
  with five columns, one of them `customer_id`, which it picks as the merge key
- artio-ingest-api on :8081 with `ARTIO_S3_PROPS` and the source DSN env var in its
  environment (they reach the `artio-run validate` it spawns), holding a
  postgres connection named `E2E_CONNECTION` (default `pg-e2e`) and the
  catalog `minio-cloud`
- artio-ingest-ui dev server on :5173 (it proxies `/v1` to :8081); built binaries
  for artio-extract/artio-load/artio-run
- playwright: `pip install pytest-playwright && playwright install chromium`
  inside the artio-ingest-api venv

## Run

    docker-compose up -d          # the source database
    python3 ui_e2e.py             # drives the browser end to end
    # then execute the written contract with artio-run and verify via pyiceberg

The journey: New pipeline, Sources (postgres connection, live table list,
Read schema), Contract (catalog, namespace `raw`, a new table name that
surfaces the create-if-absent notice and checkbox, upsert, merge-key pill),
Save draft, Generate and validate (must read `Valid`), Write contract to
disk. `E2E_DEST_TABLE` (default `raw.ui_e2e_v2`) names the new table and
`E2E_OUT` the path the contract is written to; the default is a path on the
machine this was written on, so set it.
