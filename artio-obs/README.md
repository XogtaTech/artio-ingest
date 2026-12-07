# artio-obs

The observability every process in the platform carries, with no
dependencies beyond the standard library (`go.mod` requires nothing).

| package | what |
|---|---|
| `reqid` | a request id: minted, validated on the way in, carried in the context, echoed on the way out as `X-Request-Id` |
| `metrics` | a Prometheus registry: counters, gauges, histograms, the text format, a Pushgateway push (`Registry.Push`) and an atomic textfile write (`Registry.WriteFile`); `metrics.NewHTTP` holds the request counters the middleware fills |
| `trace` | spans with W3C `traceparent` propagation (headers, and the `TRACEPARENT` variable through `ParentFromEnv`) and an OTLP/HTTP JSON exporter built by `trace.FromEnv` |
| `logx` | a JSON `slog` handler that stamps `request_id`, `trace_id` and `span_id` from the context; `logx.FromEnv` reads the variables below |
| `health` | `/live` that checks nothing and `/ready` that names its components |
| `obs` (root) | one middleware that applies all of the above with a single context copy, an admin listener (`Admin`, `ServeAdmin`), and `Runtime` to bootstrap a service |

artio-run uses `logx`, `metrics` and `trace` directly: a single-run tool has
no port to scrape, so it writes `metrics.prom` into the run directory and
pushes to a Pushgateway when asked (see the root README). artio-ingest-api has its
own Python equivalent (`artio_ingest_api/obs.py`) that emits the same header and
metric names, on `/v1/live`, `/v1/ready` and `/metrics`.

## Why not the official clients

Two of the services this serves, artio-custody's core and keyring's core,
forbid third-party code, because a key-holding process with a small import
graph is one whose supply chain can be reviewed. What Prometheus and an
OTLP collector need from a process is small enough to write: a text format
on a GET, and a JSON document on a POST. Everything emitted is standard, so
any Prometheus and any OTLP receiver accept it.

Artio Custody's and Artio Keyring's services require this module by version
and import it. They used to carry copies (`core/obs`, `core/reqid`) on the
reasoning that their cores could not depend on anything; since this module
depends on nothing itself, a requirement on it costs their import graph no
third-party code, and there is one copy to keep correct instead of three.
A change here reaches them when they re-pin (`go get …/artio-obs@<commit>`).

## One middleware, not three

`net/http.ServeMux` writes the matched pattern onto the `*Request` it
dispatches, and `Request.WithContext` returns a copy. A middleware that
attaches a context and then reads `r.Pattern` from its own variable reads
an empty string. `obs.Middleware` attaches the context once and reads the
pattern from the request the mux actually saw, so metrics
(`http_requests_total`, `http_request_duration_seconds`,
`http_requests_in_flight`) are labelled by route (`POST /v1/tokenize`) and
never by path (`/v1/subject/1234`).

## Configuration

`Runtime` reads the same variables in every service, and the services built
on it (keyring's `artio-keyringd`, custody's `tokenize`) expose the first three
as flags:

| variable | flag | effect |
|---|---|---|
| `LOG_LEVEL` | `-log-level` | `debug`, `info`, `warn`, `error` |
| `LOG_FORMAT` | `-log-format` | `json` (default) or `text` |
| `ADMIN_ADDR` | `-admin-addr` | where `/metrics`, `/live`, `/ready` and `/debug/pprof/` are served; empty disables |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | | base URL of an OTLP/HTTP collector; unset means no traces (logged once at startup) |
| `OTEL_EXPORTER_OTLP_TRACES_ENDPOINT` | | full traces URL, overriding the above |
| `OTEL_EXPORTER_OTLP_HEADERS` | | `k=v,k=v` sent with every export |
| `OTEL_SERVICE_NAME` | | overrides the service name |
| `OTEL_SDK_DISABLED` | | `true` turns tracing off even with an endpoint |
| `TRACEPARENT` | | for a command-line tool: the parent span to continue |

`artio-ingest/deploy/observability` has the stack that receives all of it.
