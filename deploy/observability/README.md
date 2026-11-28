# Observability stack

Prometheus, a Pushgateway, an OpenTelemetry collector, Tempo and Grafana,
with two dashboards provisioned: `Artio Ingest platform` and `artio-etl pipelines`.
This is the sink every service and run reports into; nothing in it is
specific to a deployment except the scrape targets in
`prometheus/prometheus.yml`.

    docker compose up -d
    open http://localhost:3000      # Grafana, anonymous viewer; admin/admin to edit

## What reports where

| Source | Metrics | Traces | Logs |
|---|---|---|---|
| artio-custody gateway, vaultsvc, tokenize | `/metrics` on `-admin-addr` | OTLP from `OTEL_EXPORTER_OTLP_ENDPOINT` | JSON on stderr |
| keyring keyvault | `/metrics` on `-admin-addr` | same | JSON on stderr |
| artio-run (each run) | `artio_run_last_*` gauges pushed to the Pushgateway with `-metrics-push`, and written to `<run dir>/metrics.prom` | one trace per run, a span per step, continued into artio-extract's vault and keyring calls | JSON on stderr |
| artio-etl (each run) | `artio_etl_last_*` gauges pushed with `-metrics-push` | — | JSON on stderr |
| artio-ingest-api | `/metrics` on its own port, with `/v1/live` and `/v1/ready` | — | JSON on stderr |

Every Go service also serves `/live` and `/ready` on its admin listener
(`artio-obs`); `/ready` names the component that is not ready.

## Pointing a process at the stack

    export OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318
    export ARTIO_PUSHGATEWAY=http://127.0.0.1:9093
    export ADMIN_ADDR=:9464            # or -admin-addr on the command line

The custody test environment (`artio-custody/deploy/testenv/up.sh`) already
starts its services with admin listeners and publishes the gateway's on
19464, which is what `prometheus.yml` scrapes by default. For keyring,
start `artio-keyringd -admin-addr :19465`. `prometheus.yml` scrapes artio-ingest-api on
`host.docker.internal:8000`; the platform demo and the UI's dev proxy start
it on 8081, so change the target to match.

Logs are JSON by default; `LOG_FORMAT=text` restores the plain form for a
terminal, and `LOG_LEVEL=debug` opens the throttle.

## The dashboards

`grafana/dashboards/artio-platform.json` (`/d/artio-platform`), five rows:

- **Runs** — the last run of every pipeline, runs per day, run and step
  durations, failed steps.
- **SLA** — time since each pipeline's last *successful* run, with amber at
  a day and red at two; the count and list of pipelines whose last run failed.
- **Data quality** — checks by verdict and rows extracted, per pipeline.
- **Tokenization volume** — values protected per run, PANs accepted by
  custody, values through keyring, vault accesses by outcome, gateway rows,
  micro-batch queue depth, keys minted / destroyed / re-wrapped, refusals.
- **Services** — request rate, 5xx ratio, p95 latency by route, in-flight
  requests, scrape health, vault access latency.

`grafana/dashboards/artio-etl-pipelines.json` (`/d/artio-etl-pipelines`),
four rows from the `artio_etl_last_*` gauges: **Runs** (last run per
pipeline, succeeded, duration), **Volume** (rows read from each source and
written to each target), **History (SCD2)** (versions closed, opened and
unchanged by the last merge; quality violations) and **Over time**.

Traces: Grafana → Explore → Tempo, search by service name, or paste a
trace id from a log line (`trace_id`). A run's trace is named
`artio-run <pipeline>`.

## Why runs push and services are scraped

A service has a port and a lifetime; Prometheus scrapes it. A run is a
process that exits before the next scrape, so it pushes its final state
as gauges — "what the last run of this pipeline did, and when" — grouped
by pipeline so each run replaces the previous one. Run counts come from
`changes()` on the start timestamp, which is why the gauges carry no
counters that would restart from zero every run.

## Smoke test

`./smoke.sh` brings the stack up (`docker compose`, or `docker-compose`
when the plugin is absent), pushes one synthetic run, sends one span, and
checks both arrived in Prometheus and Tempo.
