# UI end-to-end test

Drives a real browser through contract authoring against live infrastructure:

    postgres (docker) -> snook-api :8081 -> snook-ui :5173
      -> contract written to disk -> snook-run -> Iceberg REST catalog on MinIO

## Prerequisites

- The `snookbench` stack running (MinIO :9000, Iceberg REST catalog :8182) —
  see docs/local-catalog-stack.md
- This directory's docker-compose.yml (postgres source on :5433)
- snook-api running with SNOOK_S3_PROPS and the source DSN env var set
- snook-ui dev server; built binaries for snook-extract/snook-load/snook-run
- playwright: `pip install pytest-playwright && playwright install chromium`
  inside the snook-api venv

## Run

    docker-compose up -d          # source database + seed table
    python3 ui_e2e.py             # drives the browser end to end
    # then execute the written contract with snook-run and verify via pyiceberg
